#import "HTAutoMix.h"

#include <cmath>
#include <memory>

#include "AutoMix.hpp"

using namespace ht::mix;

@implementation HTSongShape {
@public
    Shape _shape;
}

- (instancetype)initWithShape:(Shape)shape {
    self = [super init];
    _shape = std::move(shape);
    return self;
}
- (double)length { return _shape.length; }
- (double)start { return _shape.start; }
- (double)end { return _shape.end; }
- (double)bpm {
    const auto &g = _shape.head ? _shape.head : _shape.tail;
    return g ? 60 / g->pulse.beat : 0;
}

- (HTSongShape *)limitedFrom:(double)start to:(double)end {
    Shape s = _shape;
    s.head = s.tail = nullptr;
    s.start = std::max(s.start, start);
    if (end > s.start + 1) s.end = std::min(s.end, end);
    s.full_until = std::min(s.full_until, s.end);
    return [[HTSongShape alloc] initWithShape:std::move(s)];
}

+ (HTSongShape *)plainWithLength:(double)length start:(double)start end:(double)end {
    Shape s;
    s.length = length;
    s.start = std::max(0.0, start);
    s.end = std::min(length, end);
    s.full_until = s.end;
    return [[HTSongShape alloc] initWithShape:std::move(s)];
}
@end

@implementation HTSongAnalyzer {
    std::unique_ptr<Small> _small;
    int _channels;
}

- (instancetype)initWithSampleRate:(double)rate channels:(NSInteger)channels {
    self = [super init];
    _channels = int(std::min<NSInteger>(std::max<NSInteger>(channels, 1), 2));
    _small = std::make_unique<Small>(rate, _channels);
    return self;
}

- (void)push:(AVAudioPCMBuffer *)buffer {
    if (!buffer.floatChannelData || buffer.format.isInterleaved || int(buffer.format.channelCount) < _channels) return;
    const float *in[2] = {buffer.floatChannelData[0], buffer.floatChannelData[_channels - 1]};
    _small->push(in, buffer.frameLength);
}

- (HTSongShape *)finish { return [[HTSongShape alloc] initWithShape:shape(*_small)]; }
@end

@implementation HTMixPlan {
    Mix _mix;
    Score _score;
    HTMixStyle _style;
    double _parts[4];
}

- (instancetype)initWithMix:(Mix)mix score:(Score)score style:(HTMixStyle)style {
    self = [super init];
    _mix = std::move(mix);
    _score = std::move(score);
    _style = style;
    const auto parts = _score.parts(_mix);
    _parts[0] = parts[0].first;
    _parts[1] = parts[0].second;
    _parts[2] = parts[1].first;
    _parts[3] = parts[1].second;
    return self;
}

static Words wordsOf(NSArray<NSNumber *> *list) {
    Words w;
    for (NSUInteger i = 0; i + 1 < list.count; i += 2) w.push_back({list[i].doubleValue, list[i + 1].doubleValue});
    return w;
}

+ (HTMixPlan *)planFrom:(HTSongShape *)current to:(HTSongShape *)next
           currentWords:(NSArray<NSNumber *> *)currentWords nextWords:(NSArray<NSNumber *> *)nextWords
               earliest:(double)earliest length:(HTMixLength)length lastStyle:(NSInteger)lastStyle {
    const Words a = wordsOf(currentWords ?: @[]), b = wordsOf(nextWords ?: @[]);
    Request r;
    r.current = &current->_shape;
    r.next = &next->_shape;
    r.current_words = currentWords ? &a : nullptr;
    r.next_words = nextWords ? &b : nullptr;
    r.earliest = earliest;
    r.length = length == HTMixLengthShort ? Length::brief : length == HTMixLengthLong ? Length::extended : Length::medium;
    if (lastStyle >= 0 && lastStyle <= 4) r.last = ht::mix::Style(int(lastStyle));
    // Zu kurze Titel: nicht mischen
    if (current->_shape.end - current->_shape.start < 20 || next->_shape.end - next->_shape.start < 20) return nil;
    auto made = plan(r);
    if (!made || made->first.length <= 0) return nil;
    return [[HTMixPlan alloc] initWithMix:made->first score:made->second style:HTMixStyle(int(made->first.style))];
}

+ (HTMixPlan *)crossfadeFrom:(HTSongShape *)current to:(HTSongShape *)next seconds:(double)seconds earliest:(double)earliest {
    const Shape &a = current->_shape, &b = next->_shape;
    // Höchstens ein Drittel des kürzeren Titels
    double length = std::min({seconds, (a.end - a.start) / 3, (b.end - b.start) / 3});
    double leaves = a.end - length;
    if (leaves < earliest) { leaves = earliest; length = a.end - leaves; }
    if (length < 0.3) return nil;
    Mix mix;
    mix.style = ht::mix::Style::fade;
    mix.leaves = leaves;
    mix.length = length;
    mix.swap = length * 0.5;
    mix.leaving.enters = leaves;
    mix.path.enters = b.start;
    return [[HTMixPlan alloc] initWithMix:mix score:Score{} style:HTMixStyleCrossfade];
}

- (HTMixStyle)style { return _style; }
- (double)leaves { return _mix.leaves; }
- (double)length { return _mix.length; }
- (double)swap { return _mix.swap; }
- (double)currentFrom { return _parts[0]; }
- (double)currentTo { return _parts[1]; }
- (double)nextFrom { return _parts[2]; }
- (double)nextTo { return _parts[3]; }
- (double)currentAt:(double)time {
    const double at = _mix.leaving.at(time);
    // Auf wenigen Schlägen gehalten: nicht weiterzählen
    return _mix.style == ht::mix::Style::loop && _mix.tempo ? std::min(at, _mix.leaves + 240 / _mix.tempo->first) : at;
}
- (double)nextAt:(double)time { return std::max(0.0, _mix.path.at(time)); }

- (AVAudioPCMBuffer *)renderCurrent:(AVAudioPCMBuffer *)current start:(int64_t)currentStart gain:(float)currentGain
                               next:(AVAudioPCMBuffer *)next start:(int64_t)nextStart gain:(float)nextGain
                          nextFrame:(int64_t *)nextFrame {
    AVAudioFormat *format = current.format;
    const int channels = int(format.channelCount);
    if (!current.floatChannelData || !next.floatChannelData || format.isInterleaved || next.format.isInterleaved
        || next.format.sampleRate != format.sampleRate || int(next.format.channelCount) != channels || channels > 2) return nil;
    const uint32_t rate = uint32_t(std::lround(format.sampleRate));

    if (_style == HTMixStyleCrossfade) {
        const int64_t frames = std::llround(_mix.length * rate);
        const int64_t a = std::llround(_mix.leaves * rate) - currentStart, b = std::llround(_mix.path.enters * rate) - nextStart;
        AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:AVAudioFrameCount(frames)];
        if (!out) return nil;
        out.frameLength = AVAudioFrameCount(frames);
        for (int c = 0; c < channels; ++c) {
            const float *x = current.floatChannelData[c], *y = next.floatChannelData[c];
            float *o = out.floatChannelData[c];
            for (int64_t i = 0; i < frames; ++i) {
                const float t = (float(i) + 0.5f) / float(frames) * float(M_PI_2);
                const float p = a + i >= 0 && a + i < int64_t(current.frameLength) ? x[a + i] * currentGain : 0;
                const float q = b + i >= 0 && b + i < int64_t(next.frameLength) ? y[b + i] * nextGain : 0;
                o[i] = p * std::cos(t) + q * std::sin(t);
            }
        }
        *nextFrame = std::llround(_mix.path.enters * rate) + frames;
        return out;
    }

    auto interleaved = [channels](AVAudioPCMBuffer *in, float gain) {
        std::vector<float> v(size_t(in.frameLength) * size_t(channels));
        for (int c = 0; c < channels; ++c) {
            const float *x = in.floatChannelData[c];
            for (size_t i = 0; i < in.frameLength; ++i) v[i * size_t(channels) + size_t(c)] = x[i] * gain;
        }
        return v;
    };
    const auto a = interleaved(current, currentGain), b = interleaved(next, nextGain);
    Score score = _score;
    score.louder += 20 * std::log10(std::max(nextGain, 1e-4f) / std::max(currentGain, 1e-4f));
    const Rendered r = render({a.data(), current.frameLength, currentStart}, {b.data(), next.frameLength, nextStart},
                              channels, rate, _mix, score);
    const size_t frames = r.samples.size() / size_t(channels);
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:AVAudioFrameCount(frames)];
    if (!out) return nil;
    out.frameLength = AVAudioFrameCount(frames);
    for (int c = 0; c < channels; ++c) {
        float *o = out.floatChannelData[c];
        for (size_t i = 0; i < frames; ++i) o[i] = r.samples[i * size_t(channels) + size_t(c)];
    }
    *nextFrame = r.next;
    return out;
}
@end
