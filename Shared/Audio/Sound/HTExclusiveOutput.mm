#import "HTExclusiveOutput.h"

#if TARGET_OS_OSX
#include <atomic>
#include <unistd.h>
#include <vector>

// Vorgehen (Gerät belegen, Format wählen, warten, zurückgeben) nach „apple-music-rust“ (MIT/Apache-2.0),
// crates/am-output/src/coreaudio.rs, siehe Vendor/apple-music-rust.

namespace {

AudioObjectPropertyAddress at(AudioObjectPropertySelector selector, AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    return {selector, scope, kAudioObjectPropertyElementMain};
}
template <class T> bool get(AudioObjectID object, AudioObjectPropertyAddress address, T &value) {
    UInt32 size = sizeof(T);
    return AudioObjectGetPropertyData(object, &address, 0, nullptr, &size, &value) == noErr && size == sizeof(T);
}
template <class T> bool set(AudioObjectID object, AudioObjectPropertyAddress address, T value) {
    return AudioObjectSetPropertyData(object, &address, 0, nullptr, sizeof(T), &value) == noErr;
}
template <class T> std::vector<T> list(AudioObjectID object, AudioObjectPropertyAddress address) {
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(object, &address, 0, nullptr, &size) != noErr) return {};
    std::vector<T> values(size / sizeof(T));
    if (AudioObjectGetPropertyData(object, &address, 0, nullptr, &size, values.data()) != noErr) return {};
    values.resize(size / sizeof(T));
    return values;
}

using Format = AudioStreamBasicDescription;
std::vector<AudioObjectID> streamsOf(AudioObjectID device) { return list<AudioObjectID>(device, at(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)); }

/// Format mit genau dieser Rate, Platz für alle Bits und möglichst wenigen überzähligen Kanälen
bool bestFormat(AudioObjectID stream, double rate, UInt32 bits, UInt32 channels, Format &best) {
    bool found = false;
    UInt32 spare = 0;
    for (const auto &one : list<AudioStreamRangedDescription>(stream, at(kAudioStreamPropertyAvailablePhysicalFormats))) {
        const Format &f = one.mFormat;
        if (f.mFormatID != kAudioFormatLinearPCM || !(f.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger))) continue;
        if (f.mFormatFlags & kAudioFormatFlagIsNonMixable) continue;
        const bool inside = one.mSampleRateRange.mMinimum <= rate && rate <= one.mSampleRateRange.mMaximum;
        if (!inside && f.mSampleRate != rate) continue;
        const UInt32 depth = f.mFormatFlags & kAudioFormatFlagIsFloat ? std::min<UInt32>(f.mBitsPerChannel, 24) : f.mBitsPerChannel;
        if (depth < bits || f.mChannelsPerFrame < channels) continue;
        const UInt32 extra = f.mChannelsPerFrame - channels;
        if (!found || extra < spare || (extra == spare && f.mBitsPerChannel > best.mBitsPerChannel)) {
            found = true;
            spare = extra;
            best = f;
            best.mSampleRate = rate;
        }
    }
    return found;
}

/// Kanäle, die ein Datenstrom mindestens haben muss (ein Strom mit zwei oder zwei mit je einem)
UInt32 leastChannels(const std::vector<AudioObjectID> &streams) { return streams.size() == 1 ? 2 : 1; }

bool fits(const std::vector<AudioObjectID> &streams, double rate, UInt32 bits) {
    Format f;
    return !streams.empty() && bestFormat(streams[0], rate, bits, leastChannels(streams), f);
}

NSError *failure(NSString *text) { return [NSError errorWithDomain:@"HomeTune.ExclusiveOutput" code:1 userInfo:@{NSLocalizedDescriptionKey : text}]; }

/// Ringpuffer (ein Schreiber, ein Leser) und das, was der Audio-Thread macht
struct Feed {
    std::vector<float> ring; // verschränkt, 2 Kanäle
    size_t frames;
    std::atomic<uint64_t> written{0}, read{0};
    std::atomic<int64_t> played{0}, underruns{0};
    std::atomic<float> volume{1};
    std::atomic<bool> flowing{false}, silence{false};

    explicit Feed(double rate) : frames(size_t(rate * 2)) { ring.assign(frames * 2, 0.f); }

    size_t waiting() const { return size_t(written.load(std::memory_order_acquire) - read.load(std::memory_order_acquire)); }

    size_t write(const float *l, const float *r, size_t count) {
        const uint64_t w = written.load(std::memory_order_relaxed);
        count = std::min(count, frames - size_t(w - read.load(std::memory_order_acquire)));
        for (size_t i = 0; i < count; ++i) {
            const size_t k = size_t((w + i) % frames) * 2;
            ring[k] = l[i];
            ring[k + 1] = r[i];
        }
        written.store(w + count, std::memory_order_release);
        return count;
    }

    /// `io` hat zusammen mindestens zwei Kanäle, ggf. auf mehrere Puffer verteilt
    void play(AudioBufferList *io) {
        for (UInt32 b = 0; b < io->mNumberBuffers; ++b) std::memset(io->mBuffers[b].mData, 0, io->mBuffers[b].mDataByteSize);
        if (!flowing.load(std::memory_order_acquire) || !io->mNumberBuffers || !io->mBuffers[0].mNumberChannels) return;
        const size_t wanted = io->mBuffers[0].mDataByteSize / (sizeof(float) * io->mBuffers[0].mNumberChannels);
        const uint64_t start = read.load(std::memory_order_relaxed);
        const size_t count = std::min(wanted, size_t(written.load(std::memory_order_acquire) - start));
        const float gain = volume.load(std::memory_order_relaxed);
        int channel = 0;
        for (UInt32 b = 0; b < io->mNumberBuffers && channel < 2; ++b) {
            float *out = static_cast<float *>(io->mBuffers[b].mData);
            const UInt32 width = io->mBuffers[b].mNumberChannels;
            for (UInt32 c = 0; c < width && channel < 2; ++c, ++channel)
                for (size_t i = 0; i < count; ++i) {
                    const float x = ring[size_t((start + i) % frames) * 2 + size_t(channel)];
                    out[i * width + c] = gain == 1 ? x : x * gain;
                }
        }
        read.store(start + count, std::memory_order_release);
        played.fetch_add(int64_t(count), std::memory_order_relaxed);
        if (count < wanted) underruns.fetch_add(1, std::memory_order_relaxed);
    }
};

OSStatus proc(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *, const AudioTimeStamp *, AudioBufferList *out,
              const AudioTimeStamp *, void *client) {
    static_cast<Feed *>(client)->play(out);
    return noErr;
}

} // namespace

@implementation HTExclusiveOutput {
    std::unique_ptr<Feed> _feed;
    std::vector<std::pair<AudioObjectID, Format>> _before;
    AudioDeviceIOProcID _proc;
    BOOL _hogged, _started, _wasDefault, _testing;
    Float64 _rateBefore;
}

+ (double)rateOfDevice:(AudioObjectID)device forRate:(double)rate {
    const auto streams = streamsOf(device);
    if (fits(streams, rate, 16)) return rate;
    // Sonst ein Vielfaches (sauberes Umrechnen) und zuletzt das Beste, was es kann
    for (double times : {2.0, 4.0, 0.5}) if (fits(streams, rate * times, 16)) return rate * times;
    for (double other : {192000.0, 176400.0, 96000.0, 88200.0, 48000.0, 44100.0}) if (fits(streams, other, 16)) return other;
    return 0;
}

- (instancetype)initForTestingWithRate:(double)rate {
    self = [super init];
    _rate = rate;
    _bits = 24;
    _testing = YES;
    _feed = std::make_unique<Feed>(rate);
    return self;
}

- (instancetype)initWithDevice:(AudioObjectID)device rate:(double)rate bits:(NSInteger)bits error:(NSError **)error {
    self = [super init];
    _device = device;
    _rate = rate;
    _feed = std::make_unique<Feed>(rate);
    const auto streams = streamsOf(device);
    if (streams.empty()) { if (error) *error = failure(@"no output"); return nil; }

    AudioObjectID usual = 0;
    _wasDefault = get(kAudioObjectSystemObject, at(kAudioHardwarePropertyDefaultOutputDevice), usual) && usual == device;
    // Allein belegen
    const pid_t own = getpid();
    pid_t owner = 0;
    if (!get(device, at(kAudioDevicePropertyHogMode), owner)) { if (error) *error = failure(@"not possible with this device"); return nil; }
    if (owner != own) {
        if (owner != -1 || !set(device, at(kAudioDevicePropertyHogMode), own) || !get(device, at(kAudioDevicePropertyHogMode), owner) || owner != own) {
            if (error) *error = failure(@"in use by another app");
            return nil;
        }
    }
    _hogged = YES;
    get(device, at(kAudioDevicePropertyNominalSampleRate), _rateBefore);

    // Format des Titels, soweit das Gerät es kann (mehr Bits sind nur Nullen)
    const UInt32 least = leastChannels(streams);
    const size_t used = streams.size() == 1 ? 1 : 2;
    for (size_t i = 0; i < std::min(used, streams.size()); ++i) {
        Format wanted, now;
        const UInt32 depth = UInt32(std::min<NSInteger>(std::max<NSInteger>(bits, 16), 24));
        if (!bestFormat(streams[i], rate, depth, least, wanted) && !bestFormat(streams[i], rate, 16, least, wanted)) {
            if (error) *error = failure(@"sample rate not supported");
            [self close];
            return nil;
        }
        if (get(streams[i], at(kAudioStreamPropertyPhysicalFormat), now)) {
            _before.push_back({streams[i], now});
            if (now.mSampleRate != wanted.mSampleRate || now.mBitsPerChannel != wanted.mBitsPerChannel
                || now.mFormatFlags != wanted.mFormatFlags || now.mChannelsPerFrame != wanted.mChannelsPerFrame)
                set(streams[i], at(kAudioStreamPropertyPhysicalFormat), wanted);
        }
        // Das Gerät stellt sich erst nach und nach um
        bool settled = false;
        for (int round = 0; round < 300 && !settled; ++round) {
            Float64 nominal = 0;
            settled = get(streams[i], at(kAudioStreamPropertyPhysicalFormat), now) && now.mSampleRate == rate && now.mBitsPerChannel == wanted.mBitsPerChannel
                && get(device, at(kAudioDevicePropertyNominalSampleRate), nominal) && nominal == rate;
            if (!settled) usleep(10000);
        }
        Format heard;
        const bool plain = get(streams[i], at(kAudioStreamPropertyVirtualFormat), heard) && heard.mFormatID == kAudioFormatLinearPCM
            && (heard.mFormatFlags & kAudioFormatFlagIsFloat) && heard.mBitsPerChannel == 32
            && !(heard.mFormatFlags & kAudioFormatFlagIsNonInterleaved);
        if (!settled || !plain) {
            if (error) *error = failure(@"format rejected");
            [self close];
            return nil;
        }
        _bits = NSInteger(now.mFormatFlags & kAudioFormatFlagIsFloat ? std::min<UInt32>(now.mBitsPerChannel, 24) : now.mBitsPerChannel);
    }

    AudioValueRange range;
    if (get(device, at(kAudioDevicePropertyBufferFrameSizeRange), range))
        set(device, at(kAudioDevicePropertyBufferFrameSize), UInt32(std::clamp(rate / 50, range.mMinimum, range.mMaximum)));
    if (AudioDeviceCreateIOProcID(device, proc, _feed.get(), &_proc) != noErr) {
        if (error) *error = failure(@"could not start");
        [self close];
        return nil;
    }
    return self;
}

- (void)dealloc { [self close]; }

- (float)volume { return _feed->volume.load(); }
- (void)setVolume:(float)volume { _feed->volume.store(std::clamp(volume, 0.f, 1.f)); }
- (int64_t)playedFrames { return _feed->played.load(); }
- (NSInteger)waitingFrames { return NSInteger(_feed->waiting()); }
- (int64_t)underruns { return _feed->underruns.load(); }
- (BOOL)running { return _feed->flowing.load(); }

- (BOOL)alive {
    if (_testing) return YES;
    if (!_hogged) return NO;
    UInt32 is = 0;
    pid_t owner = 0;
    Float64 nominal = 0;
    return get(_device, at(kAudioDevicePropertyDeviceIsAlive), is) && is && get(_device, at(kAudioDevicePropertyHogMode), owner) && owner == getpid()
        && get(_device, at(kAudioDevicePropertyNominalSampleRate), nominal) && nominal == _rate;
}

- (NSInteger)write:(AVAudioPCMBuffer *)buffer from:(NSInteger)offset {
    if (!buffer.floatChannelData || buffer.format.isInterleaved || offset >= NSInteger(buffer.frameLength)) return 0;
    const float *l = buffer.floatChannelData[0], *r = buffer.floatChannelData[buffer.format.channelCount > 1 ? 1 : 0];
    return NSInteger(_feed->write(l + offset, r + offset, size_t(NSInteger(buffer.frameLength) - offset)));
}

- (BOOL)start {
    if (_proc && !_started) {
        if (AudioDeviceStart(_device, _proc) != noErr) return NO;
        _started = YES;
    }
    _feed->flowing.store(true, std::memory_order_release);
    return YES;
}

- (void)pause {
    _feed->flowing.store(false, std::memory_order_release);
    if (_started) {
        AudioDeviceStop(_device, _proc);
        _started = NO;
    }
}

- (void)flush {
    [self pause];
    _feed->read.store(_feed->written.load());
}

- (void)close {
    if (_feed) [self pause];
    if (_proc) {
        AudioDeviceDestroyIOProcID(_device, _proc);
        _proc = nullptr;
    }
    if (!_hogged) return;
    for (const auto &[stream, format] : _before) set(stream, at(kAudioStreamPropertyPhysicalFormat), format);
    _before.clear();
    if (_rateBefore > 0) {
        // Erst zurückstellen lassen, dann freigeben
        for (int round = 0; round < 100; ++round) {
            Float64 now = 0;
            if (!get(_device, at(kAudioDevicePropertyNominalSampleRate), now) || now == _rateBefore) break;
            if (round == 10) set(_device, at(kAudioDevicePropertyNominalSampleRate), _rateBefore);
            usleep(10000);
        }
    }
    pid_t owner = 0;
    if (get(_device, at(kAudioDevicePropertyHogMode), owner) && owner == getpid()) set(_device, at(kAudioDevicePropertyHogMode), pid_t(-1));
    _hogged = NO;
    // macOS weicht beim Belegen evtl. auf ein anderes Standardgerät aus: wieder herstellen
    AudioObjectID usual = 0;
    if (_wasDefault && get(kAudioObjectSystemObject, at(kAudioHardwarePropertyDefaultOutputDevice), usual) && usual != _device)
        set(kAudioObjectSystemObject, at(kAudioHardwarePropertyDefaultOutputDevice), _device);
}

- (void)renderInto:(float *)samples frames:(NSInteger)frames channels:(NSInteger)channels {
    AudioBufferList io;
    io.mNumberBuffers = 1;
    io.mBuffers[0] = {UInt32(channels), UInt32(frames * channels * NSInteger(sizeof(float))), samples};
    _feed->play(&io);
}

@end
#endif
