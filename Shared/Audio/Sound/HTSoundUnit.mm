#import "HTSoundUnit.h"

#include <atomic>
#include <memory>
#include <os/lock.h>

#include "HTSoundCore.hpp"

using namespace ht;

namespace {

EqPoint pointOf(const HTFilterPoint &p) {
    return EqPoint{bool(p.on), Kind(int(p.kind)), p.frequency, p.gain, p.q}.sane();
}

std::vector<EqPoint> pointsOf(const HTFilterPoint *points, NSInteger count) {
    std::vector<EqPoint> out;
    for (NSInteger i = 0; i < std::min<NSInteger>(count, kMostPoints); ++i) out.push_back(pointOf(points[i]));
    return out;
}

std::vector<Filter> filtersOf(const std::vector<EqPoint> &points, double rate) {
    std::vector<Filter> out;
    for (const EqPoint &p : points) out.push_back(Filter::of(p, rate));
    return out;
}

/// Was die Einstellungen verlangen – vom Hauptthread geschrieben, vom Audio-Thread übernommen
struct Wanted {
    Setup setup;
    float reverb = 0;
    bool limit = false;
};

struct SoundState {
    // Einstellungen (nur Hauptthread)
    std::vector<EqPoint> points;
    float decibels = 0;
    double rate = 48000;
    Wanted wanted;

    os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    Wanted shared;
    std::atomic<bool> resetPending{false}, active{false};

    // Audio-Thread
    Wanted now;
    Equalizer equalizer;
    Reverb reverb;
    Limiter limiter;
    AudioBufferList *inputList = nullptr;
    std::vector<float> memory[kChannels], spare;
    int capacity = 0, channels = 2;

    SoundState() { inputList = static_cast<AudioBufferList *>(calloc(1, offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * kChannels)); }
    ~SoundState() { free(inputList); }

    void publish() {
        Setup s;
        s.gain = decibels == 0 ? 1 : std::pow(10.0, double(decibels) / 20);
        s.count = int(points.size());
        for (int i = 0; i < s.count; ++i) s.filters[i] = Filter::of(points[size_t(i)], rate);
        wanted.setup = s;
        os_unfair_lock_lock(&lock);
        shared = wanted;
        os_unfair_lock_unlock(&lock);
    }

    void configure(double r, int ch, int maxFrames) {
        rate = r;
        channels = std::min(ch, kChannels);
        capacity = maxFrames;
        for (auto &m : memory) m.assign(size_t(maxFrames), 0.f);
        spare.assign(size_t(maxFrames), 0.f);
        publish();
        equalizer.configure(r);
        reverb.configure(r);
        limiter.configure(r);
        now = wanted;
        equalizer.reset(now.setup);
    }

    void process(AudioBufferList *io, int frames) {
        if (os_unfair_lock_trylock(&lock)) {
            now = shared;
            os_unfair_lock_unlock(&lock);
        }
        if (resetPending.exchange(false)) {
            equalizer.reset(now.setup);
            if (reverb.heard()) reverb.configure(rate);
            limiter.reset();
        }
        float *samples[kChannels];
        samples[0] = static_cast<float *>(io->mBuffers[0].mData);
        samples[1] = channels > 1 ? static_cast<float *>(io->mBuffers[1].mData) : spare.data();
        const bool shaping = equalizer.shaping() || !now.setup.plain();
        const bool echo = now.reverb > 0 || reverb.heard();
        const bool any = shaping || echo || now.limit || limiter.active();
        active.store(any, std::memory_order_relaxed);
        if (!any) return;
        if (channels == 1) std::memcpy(spare.data(), samples[0], size_t(frames) * sizeof(float));
        equalizer.process(samples, frames, now.setup);
        reverb.process(samples, frames, now.reverb);
        limiter.process(samples, frames, shaping || echo || now.limit);
    }
};

} // namespace

void HTBandPoints(const float *asked, double sampleRate, HTFilterPoint *points) {
    const std::vector<EqPoint> all = bandPoints(asked, sampleRate);
    for (int i = 0; i < kBands; ++i) points[i] = {YES, HTFilterKindPeak, all[size_t(i)].frequency, all[size_t(i)].gain, all[size_t(i)].q};
}

void HTFilterResponse(const HTFilterPoint *points, NSInteger pointCount, double sampleRate,
                      const float *frequencies, float *decibels, NSInteger count) {
    const auto filters = filtersOf(pointsOf(points, pointCount), sampleRate);
    for (NSInteger i = 0; i < count; ++i) {
        double sum = 0;
        for (const Filter &f : filters) sum += f.at(kTau * double(frequencies[i]) / std::max(1.0, sampleRate));
        decibels[i] = float(sum);
    }
}

float HTFilterHighest(const HTFilterPoint *points, NSInteger pointCount, double sampleRate) {
    const auto all = pointsOf(points, pointCount);
    return float(highest(filtersOf(all, sampleRate), all, sampleRate));
}

void HTLimitBuffer(AVAudioPCMBuffer *buffer) {
    const int channels = std::min(int(buffer.format.channelCount), kChannels);
    const size_t frames = buffer.frameLength;
    if (!buffer.floatChannelData || buffer.format.isInterleaved || frames == 0) return;
    float peak = 0;
    for (int c = 0; c < channels; ++c)
        for (size_t i = 0; i < frames; ++i) peak = std::max(peak, std::fabs(buffer.floatChannelData[c][i]));
    if (peak <= Limiter::highestPeak()) return;
    const double rate = buffer.format.sampleRate;
    Limiter limiter;
    limiter.configure(rate);
    // Vorlauf mit Stille, damit er am ersten Sample schon ganz greift; danach um die Vorausschau zurückschieben
    const size_t warm = limiter.lookahead() + size_t(rate * 0.02), late = warm + limiter.lookahead();
    std::vector<float> work[kChannels];
    for (int c = 0; c < kChannels; ++c) {
        work[c].assign(frames + late, 0.f);
        std::memcpy(work[c].data() + warm, buffer.floatChannelData[std::min(c, channels - 1)], frames * sizeof(float));
    }
    float *io[kChannels] = {work[0].data(), work[1].data()};
    limiter.process(io, int(frames + late), true);
    const size_t join = std::min(frames, size_t(rate * 0.05));
    for (int c = 0; c < channels; ++c) {
        float *out = buffer.floatChannelData[c];
        for (size_t i = 0; i < frames; ++i) {
            const float wet = work[c][i + late];
            const size_t left = frames - i;
            const float part = left > join ? 1.f : float(left - 1) / float(join);
            out[i] = std::clamp(out[i] + (wet - out[i]) * part, -1.f, 1.f);
        }
    }
}

@implementation HTSoundUnit {
    std::unique_ptr<SoundState> _state;
    AUAudioUnitBus *_inputBus;
    AUAudioUnitBus *_outputBus;
    AUAudioUnitBusArray *_inputBusArray;
    AUAudioUnitBusArray *_outputBusArray;
}

+ (AudioComponentDescription)componentDescription {
    AudioComponentDescription d = {};
    d.componentType = kAudioUnitType_Effect;
    d.componentSubType = 'htsn';
    d.componentManufacturer = 'Htun';
    return d;
}

+ (void)registerOnce {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [AUAudioUnit registerSubclass:self asComponentDescription:[self componentDescription] name:@"HomeTune: Klang" version:1];
    });
}

- (instancetype)initWithComponentDescription:(AudioComponentDescription)componentDescription
                                     options:(AudioComponentInstantiationOptions)options
                                       error:(NSError **)outError {
    self = [super initWithComponentDescription:componentDescription options:options error:outError];
    if (!self) return nil;
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
    _inputBus = [[AUAudioUnitBus alloc] initWithFormat:format error:outError];
    _outputBus = [[AUAudioUnitBus alloc] initWithFormat:format error:outError];
    if (!_inputBus || !_outputBus) return nil;
    _inputBus.maximumChannelCount = kChannels;
    _outputBus.maximumChannelCount = kChannels;
    _inputBusArray = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self busType:AUAudioUnitBusTypeInput busses:@[_inputBus]];
    _outputBusArray = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self busType:AUAudioUnitBusTypeOutput busses:@[_outputBus]];
    _state = std::make_unique<SoundState>();
    self.maximumFramesToRender = 4096;
    return self;
}

- (AUAudioUnitBusArray *)inputBusses { return _inputBusArray; }
- (AUAudioUnitBusArray *)outputBusses { return _outputBusArray; }
- (BOOL)canProcessInPlace { return YES; }

- (void)setPoints:(const HTFilterPoint *)points count:(NSInteger)count gain:(float)decibels {
    _state->points = points ? pointsOf(points, count) : std::vector<EqPoint>();
    _state->decibels = std::isfinite(decibels) ? std::clamp(decibels, -60.f, 24.f) : 0;
    _state->publish();
}

- (float)reverb { return _state->wanted.reverb; }
- (void)setReverb:(float)reverb {
    _state->wanted.reverb = std::isfinite(reverb) ? std::clamp(reverb, 0.f, 1.f) : 0;
    _state->publish();
}
- (BOOL)limit { return _state->wanted.limit; }
- (void)setLimit:(BOOL)limit {
    _state->wanted.limit = limit;
    _state->publish();
}
- (BOOL)processingActive { return _state->active.load(); }

- (BOOL)allocateRenderResourcesAndReturnError:(NSError **)outError {
    if (![super allocateRenderResourcesAndReturnError:outError]) return NO;
    AVAudioFormat *inF = _inputBus.format, *outF = _outputBus.format;
    if (inF.channelCount != outF.channelCount || inF.sampleRate != outF.sampleRate || outF.channelCount > kChannels
        || outF.commonFormat != AVAudioPCMFormatFloat32 || outF.isInterleaved || inF.isInterleaved) {
        if (outError) *outError = [NSError errorWithDomain:NSOSStatusErrorDomain code:kAudioUnitErr_FormatNotSupported userInfo:nil];
        return NO;
    }
    _state->configure(outF.sampleRate, int(outF.channelCount), int(MAX(self.maximumFramesToRender, 512)));
    return YES;
}

- (void)reset {
    [super reset];
    _state->resetPending.store(true);
}

- (AUInternalRenderBlock)internalRenderBlock {
    SoundState *state = _state.get();
    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *actionFlags, const AudioTimeStamp *timestamp,
                              AUAudioFrameCount frameCount, NSInteger outputBusNumber, AudioBufferList *outputData,
                              const AURenderEvent *realtimeEventListHead, AURenderPullInputBlock pullInputBlock) {
        if (!pullInputBlock) return kAudioUnitErr_NoConnection;
        if (int(frameCount) > state->capacity) return kAudioUnitErr_TooManyFramesToProcess;
        if (int(outputData->mNumberBuffers) < state->channels) return kAudioUnitErr_FormatNotSupported;
        // Direkt in den Ausgang holen und dort bearbeiten
        for (int c = 0; c < state->channels; ++c) {
            if (!outputData->mBuffers[c].mData) outputData->mBuffers[c].mData = state->memory[c].data();
            outputData->mBuffers[c].mDataByteSize = UInt32(frameCount * sizeof(float));
        }
        AudioBufferList *in = state->inputList;
        in->mNumberBuffers = UInt32(state->channels);
        for (int c = 0; c < state->channels; ++c) in->mBuffers[c] = outputData->mBuffers[c];
        AudioUnitRenderActionFlags flags = 0;
        const AUAudioUnitStatus error = pullInputBlock(&flags, timestamp, frameCount, 0, in);
        if (error != noErr) return error;
        for (int c = 0; c < state->channels; ++c) {
            // Der Vorgänger darf eigene Puffer zurückgeben
            if (in->mBuffers[c].mData != outputData->mBuffers[c].mData)
                std::memcpy(outputData->mBuffers[c].mData, in->mBuffers[c].mData, frameCount * sizeof(float));
        }
        state->process(outputData, int(frameCount));
        return noErr;
    };
}

@end

@implementation HTLoudnessMeter {
    std::unique_ptr<LoudnessMeter> _meter;
    int _channels;
}

- (instancetype)initWithSampleRate:(double)rate channels:(NSInteger)channels {
    self = [super init];
    _channels = int(std::clamp<NSInteger>(channels, 1, kChannels));
    _meter = std::make_unique<LoudnessMeter>(rate, _channels);
    return self;
}

- (void)push:(AVAudioPCMBuffer *)buffer {
    if (!buffer.floatChannelData || buffer.format.isInterleaved || int(buffer.format.channelCount) < _channels) return;
    const float *samples[kChannels] = {buffer.floatChannelData[0], buffer.floatChannelData[_channels > 1 ? 1 : 0]};
    _meter->push(samples, buffer.frameLength);
}

- (double)loudness { return _meter->lufs(); }
- (float)peak { return _meter->peak(); }

@end
