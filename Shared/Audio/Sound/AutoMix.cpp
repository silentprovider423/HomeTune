// C++-Portierung aus „apple-music-rust“ (MIT/Apache-2.0), siehe AutoMix.hpp und Vendor/apple-music-rust.
#include "AutoMix.hpp"

#include <Accelerate/Accelerate.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <functional>
#include <limits>
#include <thread>

namespace ht::mix {

namespace {

constexpr double kTau = 6.283185307179586476925286766559;
constexpr float kPiF = 3.14159265358979323846f;
constexpr double kStep = 0.1;
constexpr double kBar = 4;
constexpr float kTrust = 0.35f;

template <class T> T limit(T v, T lo, T hi) { return v < lo ? lo : (v > hi ? hi : v); }
int64_t mod(int64_t a, int64_t b) { const int64_t r = a % b; return r < 0 ? r + b : r; }

/// FFT reeller Werte (Accelerate). Vorwärts wie üblich skaliert, rückwärts ohne Teilung durch n.
class RealFFT {
public:
    explicit RealFFT(size_t n) : n(n), log(vDSP_Length(std::lround(std::log2(double(n))))), setup(vDSP_create_fftsetup(log, kFFTRadix2)), re(n / 2), im(n / 2) {}
    ~RealFFT() { vDSP_destroy_fftsetup(setup); }
    RealFFT(const RealFFT &) = delete;

    /// re/im je n/2 Werte; im[0] enthält die Nyquist-Stelle (gepackt). Werte sind 2× der üblichen Skalierung.
    void forward(const float *in) {
        DSPSplitComplex z{re.data(), im.data()};
        vDSP_ctoz(reinterpret_cast<const DSPComplex *>(in), 2, &z, 1, n / 2);
        vDSP_fft_zrip(setup, &z, 1, log, kFFTDirection_Forward);
    }
    void backward(float *out) {
        DSPSplitComplex z{re.data(), im.data()};
        vDSP_fft_zrip(setup, &z, 1, log, kFFTDirection_Inverse);
        vDSP_ztoc(&z, 1, reinterpret_cast<DSPComplex *>(out), 2, n / 2);
    }
    /// Leistung (übliche Skalierung) für Stelle 0…n/2−1
    void powers(float *out) const {
        out[0] = re[0] * re[0] * 0.25f;
        for (size_t i = 1; i < n / 2; ++i) out[i] = (re[i] * re[i] + im[i] * im[i]) * 0.25f;
    }

    const size_t n;

private:
    const vDSP_Length log;
    FFTSetup setup;

public:
    std::vector<float> re, im;
};

float usualOf(std::vector<float> values) {
    if (values.empty()) return -120;
    std::sort(values.begin(), values.end());
    return values[values.size() * 7 / 10];
}

} // namespace

// MARK: - Aufbau (shape.rs)

float Shape::usual() const { return usualOf(levels); }

Small::Small(double r, int ch) : channels(std::max(1, ch)) {
    const size_t part = size_t(std::max(1.0, std::round(r / 22050.0)));
    rate = r / double(part);
    every = part * size_t(channels);
}

void Small::push(const float *const *in, size_t frames) {
    for (size_t i = 0; i < frames; ++i)
        for (int c = 0; c < channels; ++c) {
            sum += in[c][i];
            if (++count == every) {
                samples.push_back(sum / float(every));
                sum = 0;
                count = 0;
            }
        }
}

namespace {

constexpr size_t kFrame = 1024, kHop = 128, kTones = 8192;
constexpr double kSide = 90;
constexpr float kFloor = -18;
using Notes = std::array<float, 12>;

struct Edges { std::vector<float> levels; double start, end, full_until; };

Edges edgesOf(const std::vector<float> &samples, double rate) {
    const double length = double(samples.size()) / rate;
    const size_t step = std::max<size_t>(size_t(rate * kStep), 1);
    std::vector<float> levels;
    for (size_t from = 0; from < samples.size(); from += step) {
        const size_t to = std::min(from + step, samples.size());
        float power = 0;
        for (size_t i = from; i < to; ++i) power += samples[i] * samples[i];
        power /= float(to - from);
        levels.push_back(10 * std::log10(std::max(power, 1e-12f)));
    }
    const float usual = usualOf(levels);
    const float audible = std::max(usual - 38, -62.f);
    int64_t first = -1, last = -1;
    for (size_t i = 0; i < levels.size(); ++i)
        if (levels[i] > audible) { if (first < 0) first = int64_t(i); last = int64_t(i); }
    if (first < 0) return {std::move(levels), 0, length, length};
    // Über eine Sekunde geglättet, damit eine Pause nicht als Ende gilt
    int64_t full = -1;
    for (int64_t at = int64_t(levels.size()) - 1; at >= 0; --at) {
        const int64_t from = std::max<int64_t>(at - 9, 0);
        float sum = 0;
        for (int64_t i = from; i <= at; ++i) sum += levels[size_t(i)];
        if (sum / float(at - from + 1) > usual - 9) { full = at; break; }
    }
    const double end = std::min(double(last + 1) * kStep, length);
    const double until = std::min(full < 0 ? end : double(full + 1) * kStep, end);
    return {std::move(levels), double(first) * kStep, end, until};
}

double valueAt(const float *curve, size_t size, double place) {
    if (place < 0) return 0;
    const size_t index = size_t(place);
    auto value = [&](size_t i) { return i < size ? double(curve[i]) : 0.0; };
    const double part = place - double(index);
    return value(index) * (1 - part) + value(index + 1) * part;
}
double valueAt(const std::vector<float> &curve, double place) { return valueAt(curve.data(), curve.size(), place); }

std::vector<float> hann(size_t size) {
    std::vector<float> w(size);
    const float turn = float(kTau) / float(size);
    for (size_t i = 0; i < size; ++i) w[i] = 0.5f - 0.5f * std::cos(turn * float(i));
    return w;
}

/// Was sich vom Mittel der Sekunde ringsum abhebt
std::vector<float> aboveMean(const std::vector<float> &values, double rate) {
    const size_t half = size_t(rate / double(kHop) * 0.5), n = values.size();
    std::vector<double> sums(n + 1, 0.0);
    for (size_t i = 0; i < n; ++i) sums[i + 1] = sums[i] + double(values[i]);
    std::vector<float> out(n);
    for (size_t at = 0; at < n; ++at) {
        const size_t from = at > half ? at - half : 0, to = std::min(at + half, n);
        const double mean = (sums[to] - sums[from]) / double(std::max<size_t>(to - from, 1));
        out[at] = float(limit((double(values[at]) - mean) / (mean + 0.05), 0.0, 6.0));
    }
    return out;
}

struct Sound {
    double rate = 0;
    std::vector<float> onset, kicks;
    std::vector<std::array<float, 3>> bands;
    std::vector<Notes> tones;

    double hops() const { return rate / double(kHop); }
    double hop(double time) const { return (time * rate - double(kFrame) * 0.5) / double(kHop); }
    double time(double hop) const { return (hop * double(kHop) + double(kFrame) * 0.5) / rate; }
    const Notes *notes(double time) const {
        const double index = (time * rate - double(kTones) * 0.5) / double(kTones / 4);
        const size_t i = size_t(std::max(std::round(index), 0.0));
        return i < tones.size() ? &tones[i] : nullptr;
    }

    static Sound measure(const std::vector<float> &samples, double rate) {
        Sound s;
        s.rate = rate;
        std::thread other([&] { s.tones = tonesOf(samples, rate); });
        s.measureOnsets(samples);
        other.join();
        return s;
    }

private:
    static std::vector<Notes> tonesOf(const std::vector<float> &samples, double rate) {
        std::vector<Notes> out;
        if (samples.size() <= kTones) return out;
        RealFFT fft(kTones);
        const auto window = hann(kTones);
        const float width = float(rate / double(kTones));
        std::vector<int> classes(kTones / 2, -1);
        for (size_t bin = 1; bin < kTones / 2; ++bin) {
            const float hz = float(bin) * width;
            if (hz < 60 || hz > 2000) continue;
            const float midi = 69 + 12 * std::log2(hz / 440);
            classes[bin] = int(mod(int64_t(std::round(midi)), 12));
        }
        std::vector<float> part(kTones), power(kTones / 2);
        for (size_t at = 0; at < samples.size() - kTones; at += kTones / 4) {
            vDSP_vmul(&samples[at], 1, window.data(), 1, part.data(), 1, kTones);
            fft.forward(part.data());
            fft.powers(power.data());
            Notes chroma{};
            for (size_t bin = 1; bin < kTones / 2; ++bin)
                if (classes[bin] >= 0) chroma[size_t(classes[bin])] += power[bin];
            float sum = 0;
            for (float v : chroma) sum += v;
            if (sum > 0) for (float &v : chroma) v /= sum;
            out.push_back(chroma);
        }
        return out;
    }

    void measureOnsets(const std::vector<float> &samples) {
        constexpr size_t BANDS = 30, BACK = 4;
        RealFFT fft(kFrame);
        const auto window = hann(kFrame);
        const double hz = rate / double(kFrame), top = std::min(rate * 0.45, 10000.0);
        auto edge = [&](size_t band) { return size_t(std::round(40.0 * std::pow(top / 40.0, double(band) / double(BANDS)) / hz)); };
        using Range = std::pair<size_t, size_t>;
        std::array<Range, BANDS> ranges;
        for (size_t b = 0; b < BANDS; ++b) ranges[b] = {edge(b), std::max(edge(b + 1), edge(b) + 1)};
        auto bin = [&](double h) { return size_t(std::round(h / hz)); };
        const Range three[3] = {{bin(35), bin(150)}, {bin(250), bin(3000)}, {bin(5000), bin(top)}};
        std::vector<std::array<float, BANDS>> history;
        std::vector<float> all, bass, part(kFrame), powers(kFrame / 2);
        if (samples.size() > kFrame)
            for (size_t at = 0; at < samples.size() - kFrame; at += kHop) {
                vDSP_vmul(&samples[at], 1, window.data(), 1, part.data(), 1, kFrame);
                fft.forward(part.data());
                fft.powers(powers.data());
                auto power = [&](Range r) {
                    float sum = 0;
                    for (size_t i = r.first; i < std::min(r.second, powers.size()); ++i) sum += powers[i];
                    return sum;
                };
                bands.push_back({power(three[0]), power(three[1]), power(three[2])});
                std::array<float, BANDS> sizes;
                for (size_t b = 0; b < BANDS; ++b) sizes[b] = std::log(1 + 4 * std::sqrt(power(ranges[b])));
                const size_t now = history.size();
                float sum = 0, low = 0;
                for (size_t b = 0; b < BANDS; ++b) {
                    const float rise = std::max(sizes[b] - (now >= BACK ? history[now - BACK][b] : sizes[b]), 0.f);
                    sum += rise;
                    if (double(ranges[b].first) * hz < 150) low += rise;
                }
                all.push_back(sum);
                bass.push_back(low);
                history.push_back(sizes);
            }
        onset = aboveMean(all, rate);
        kicks = aboveMean(bass, rate);
    }
};

double comb(const float *curve, size_t size, double period, double phase) {
    const size_t count = size_t(std::max((double(size) - phase) / period, 1.0));
    double sum = 0;
    for (size_t beat = 0; beat < count; ++beat) sum += valueAt(curve, size, phase + double(beat) * period);
    return sum / double(count);
}

std::pair<double, double> bestPhase(const float *curve, size_t size, double period) {
    std::pair<double, double> best{0, 0};
    const size_t steps = size_t(period * 2);
    for (size_t step = 0; step < steps; ++step) {
        const double phase = double(step) * 0.5, value = comb(curve, size, period, phase);
        if (value > best.second) best = {phase, value};
    }
    return best;
}

struct Beat { double period, phase, trust; };

Beat follow(const float *onset, size_t size, double mean, double rough) {
    // Die genaue Dauer ist die, die nach dem ganzen Titel noch passt
    auto strength = [&](double period) {
        auto turns = [&](double harmonic) {
            const double step = kTau * harmonic / period, sin = std::sin(step), cos = std::cos(step);
            double x = 0, y = 0, a = 1, b = 0;
            for (size_t i = 0; i < size; ++i) {
                x += double(onset[i]) * a;
                y += double(onset[i]) * b;
                const double na = a * cos - b * sin;
                b = a * sin + b * cos;
                a = na;
            }
            return std::hypot(x, y);
        };
        return turns(1) + turns(2);
    };
    double period = rough;
    const double fine = period / double(size) / 4;
    const std::pair<double, double> rounds[] = {{0.02, fine}, {fine * 1.5, fine / 10}};
    for (const auto &[reach, step] : rounds) {
        const double center = period;
        const int count = int(std::ceil(reach / step));
        double most = -1;
        for (int i = -count; i <= count; ++i) {
            const double tried = center * (1 + step * double(i)), value = strength(tried);
            if (value >= most) { most = value; period = tried; }
        }
    }
    const auto [phase, onBeat] = bestPhase(onset, size, period);
    // Gleichmäßig heißt: Jeder Abschnitt hat seine Schläge für sich genommen an denselben Stellen
    const size_t parts = size_t(std::max(std::round(double(size) / (period * 32)), 5.0)), part = size / parts;
    double agree = 0, voting = 0;
    for (size_t index = 0; index < parts; ++index) {
        const size_t from = index * part;
        const auto [own, strong] = bestPhase(onset + from, part, period);
        double level = 0;
        for (size_t i = 0; i < part; ++i) level += double(onset[from + i]);
        level /= double(part);
        if (level < mean * 0.25 || strong < level * 1.6) continue;
        double off = (own + double(from) - phase) / period;
        off = std::fabs(off - std::round(off));
        voting += 1;
        if (off < 0.09) agree += 1;
    }
    const double contrast = limit((onBeat / mean - 1.4) / 1.6, 0.0, 1.0);
    const double trust = voting >= std::max(double(parts) * 0.4, 3.0) ? agree / voting * std::sqrt(contrast) : 0;
    return {period, phase, trust};
}

size_t firstBeat(const Sound &sound, double period, double phase, size_t last) {
    const size_t beats = size_t(std::max((double(last) - phase) / period, 0.0));
    std::array<double, 4> kicks{}, chords{};
    const double side = period / sound.hops() * 0.75;
    for (size_t beat = 0; beat < beats; ++beat) {
        const double hop = phase + double(beat) * period;
        kicks[beat % 4] += valueAt(sound.kicks, hop);
        const double time = sound.time(hop);
        const Notes *before = sound.notes(time - side), *after = sound.notes(time + side);
        if (before && after) {
            double change = 0;
            for (size_t i = 0; i < 12; ++i) change += double(std::fabs((*before)[i] - (*after)[i]));
            chords[beat % 4] += change;
        }
    }
    auto share = [](std::array<double, 4> v) {
        const double total = std::max(v[0] + v[1] + v[2] + v[3], 1e-9);
        for (double &x : v) x /= total;
        return v;
    };
    kicks = share(kicks);
    chords = share(chords);
    size_t best = 0;
    double most = -1;
    for (size_t i = 0; i < 4; ++i) {
        const double w = kicks[i] + 2 * chords[i];
        if (w >= most) { most = w; best = i; }
    }
    return best;
}

float changeAt(const std::vector<Bar> &bars, int64_t index) {
    auto mean = [&](int64_t from) {
        Bar sum;
        for (int64_t at = from; at < from + 4; ++at) {
            const Bar *bar = at >= 0 && at < int64_t(bars.size()) ? &bars[size_t(at)] : nullptr;
            sum.bass += std::max(bar ? bar->bass : kFloor, kFloor) / 4;
            sum.middle += std::max(bar ? bar->middle : kFloor, kFloor) / 4;
            sum.high += std::max(bar ? bar->high : kFloor, kFloor) / 4;
            sum.beat += (bar ? std::min(bar->beat, 1.5f) : 0) / 4;
            if (bar) for (size_t i = 0; i < 12; ++i) sum.notes[i] += bar->notes[i] / 4;
        }
        return sum;
    };
    const Bar before = mean(index - 4), after = mean(index);
    float notes = 0;
    for (size_t i = 0; i < 12; ++i) notes += std::fabs(before.notes[i] - after.notes[i]);
    return std::fabs(before.bass - after.bass) / 8 + std::fabs(before.middle - after.middle) / 8
        + std::fabs(before.high - after.high) / 8 + std::fabs(before.beat - after.beat) + notes;
}

float dropAt(const std::vector<Bar> &bars, size_t index) {
    Bar silent;
    silent.bass = silent.middle = silent.high = kFloor;
    const Bar &here = bars[index];
    const Bar &before = index >= 1 ? bars[index - 1] : silent, &earlier = index >= 2 ? bars[index - 2] : silent;
    const size_t to = std::min(index + 8, bars.size());
    auto stays = [&](float Bar::*get) {
        std::vector<float> values;
        for (size_t i = index; i < to; ++i) values.push_back(bars[i].*get);
        std::sort(values.begin(), values.end());
        return values[values.size() / 2];
    };
    auto came = [&](float Bar::*get) {
        const float now = std::min(here.*get, stays(get) + 1);
        const float was = std::max(std::max(before.*get, earlier.*get - 4), kFloor);
        return limit(now - was, 0.f, 14.f);
    };
    const float strong = limit((std::min(stays(&Bar::bass), here.bass + 1) + 7) / 5, 0.f, 1.f);
    const float sum = came(&Bar::bass) + 0.5f * came(&Bar::high) + 0.4f * came(&Bar::middle);
    return limit((sum - 3) / 9, 0.f, 1.f) * strong;
}

std::vector<Bar> barsOf(const Sound &sound, const Pulse &pulse, size_t count) {
    const double lasting = pulse.beat * kBar;
    std::vector<Bar> bars(count);
    for (size_t index = 0; index < count; ++index) {
        const double begins = pulse.bar + double(index) * lasting;
        auto hop = [&](double time) { return std::min(size_t(std::max(sound.hop(time), 0.0)), sound.bands.size()); };
        const size_t from = hop(begins), to = hop(begins + lasting);
        auto power = [&](size_t band) {
            float sum = 0;
            for (size_t i = from; i < to; ++i) sum += sound.bands[i][band];
            return 10 * std::log10(std::max(sum / float(std::max<size_t>(to - from, 1)), 1e-9f));
        };
        Bar &bar = bars[index];
        for (int quarter = 0; quarter < 8; ++quarter)
            if (const Notes *n = sound.notes(begins + lasting * (double(quarter) + 0.5) / 8))
                for (size_t i = 0; i < 12; ++i) bar.notes[i] += (*n)[i] / 8;
        double marked = 0;
        for (int beat = 0; beat < 4; ++beat) {
            const double h = sound.hop(begins + double(beat) * pulse.beat);
            double most = 0;
            for (double by : {-1.0, 0.0, 1.0}) most = std::max(most, valueAt(sound.onset, h + by));
            marked += most;
        }
        bar.bass = power(0);
        bar.middle = power(1);
        bar.high = power(2);
        bar.beat = float(marked / 4);
    }
    auto level = [&](float Bar::*get) {
        std::vector<float> v;
        for (const Bar &b : bars) v.push_back(b.*get);
        return usualOf(std::move(v));
    };
    const float usual[4] = {level(&Bar::bass), level(&Bar::middle), level(&Bar::high), std::max(level(&Bar::beat), 1e-3f)};
    for (Bar &b : bars) { b.bass -= usual[0]; b.middle -= usual[1]; b.high -= usual[2]; b.beat /= usual[3]; }
    std::vector<float> changes(count + 1);
    for (size_t i = 0; i <= count; ++i) changes[i] = changeAt(bars, int64_t(i));
    // Eine Änderung wirkt einige Takte lang: Ihr Platz ist dort, wo sie am schärfsten ist
    std::vector<float> peaks(count);
    for (size_t i = 0; i < count; ++i) peaks[i] = std::max(changes[i] - 0.5f * ((i ? changes[i - 1] : 0) + changes[i + 1]), 0.f);
    auto sorted = peaks;
    std::sort(sorted.begin(), sorted.end());
    const float most = std::max(count ? sorted[count * 19 / 20] : 1.f, 0.1f);
    std::vector<float> turns(count), supports(count), drops(count);
    for (size_t i = 0; i < count; ++i) turns[i] = std::min(peaks[i] / most, 1.f);
    // Teile sind acht Takte lang oder ein Vielfaches
    for (size_t i = 0; i < count; ++i) {
        float sum = 0;
        for (int times = -4; times <= 4; ++times) {
            const int64_t at = int64_t(i) + times * 8;
            if (at >= 0 && at < int64_t(count)) sum += turns[size_t(at)] / (1 + float(std::abs(times)) * 0.35f);
        }
        supports[i] = sum;
        drops[i] = dropAt(bars, i);
    }
    for (size_t i = 0; i < count; ++i) {
        float best = 0.05f;
        for (size_t k = i > 4 ? i - 4 : 0; k < std::min(i + 4, count); ++k) best = std::max(best, supports[k]);
        bars[i].turn = turns[i];
        bars[i].seam = supports[i] / best;
        bars[i].drop = drops[i];
    }
    return bars;
}

std::shared_ptr<const Grid> gridOf(const Sound &sound, double from, double to) {
    const double hops = sound.hops();
    const size_t first = size_t(std::max(sound.hop(from), 0.0));
    const size_t last = std::min(size_t(std::max(sound.hop(to), 0.0)), sound.onset.size());
    if (first > last) return nullptr;
    const float *onset = sound.onset.data() + first;
    const size_t size = last - first;
    if (double(size) < hops * 12) return nullptr;
    double mean = 0;
    for (size_t i = 0; i < size; ++i) mean += double(onset[i]);
    mean /= double(size);
    if (mean < 1e-3) return nullptr;
    // Ähnlichkeit des Klangs mit sich selbst etwas später
    const size_t lags = size_t(hops * 4.2);
    std::vector<float> likeness(lags);
    for (size_t lag = 0; lag < lags; ++lag) {
        double sum = 0;
        for (size_t i = 0; i + lag < size; ++i) sum += double(onset[i] * onset[i + lag]);
        likeness[lag] = float(std::max(sum / double(size - lag) - mean * mean, 0.0));
    }
    // Tempo 66…180, bevorzugt das, was man mittippen würde
    auto score = [&](double lag) {
        const double bpm = 60 * hops / lag, by = std::log2(bpm / 115) / 0.65;
        double repeats = 0;
        for (int times = 1; times <= 4; ++times) repeats += valueAt(likeness, lag * double(times));
        return repeats * std::exp(-0.5 * by * by);
    };
    const double least = hops * 60 / 180, most = hops * 60 / 66;
    const size_t places = size_t((most - least) * 4);
    if (!places) return nullptr;
    double rough = least, top = -1;
    for (size_t step = 0; step < places; ++step) {
        const double lag = least + double(step) * 0.25, value = score(lag);
        if (value >= top) { top = value; rough = lag; }
    }
    // Punktierte Rhythmen sehen bei 2/3 oder 3/4 ihres Tempos ähnlich aus
    std::optional<std::pair<double, Beat>> found;
    const std::pair<double, double> shares[] = {{1, 1}, {1.5, 0.85}, {2.0 / 3, 0.85}, {4.0 / 3, 0.85}, {0.75, 0.85}};
    for (const auto &[share, handicap] : shares) {
        const double period = rough * share;
        if (period < least || period > most) continue;
        const Beat beat = follow(onset, size, mean, period);
        const double worth = beat.trust * handicap;
        if (!found || worth > found->first) found = {{worth, beat}};
        if (share == 1 && worth > 0.75) break;
    }
    if (!found) return nullptr;
    const Beat beat = found->second;
    const double phase = beat.phase + double(first);
    const double bar = sound.time(phase + double(firstBeat(sound, beat.period, phase, last)) * beat.period);
    auto grid = std::make_shared<Grid>();
    grid->pulse = {beat.period / hops, bar, float(beat.trust)};
    grid->bars = barsOf(sound, grid->pulse, size_t(std::max(std::floor((to - bar) / (grid->pulse.beat * kBar)), 0.0)));
    return grid;
}

} // namespace

Shape shape(const Small &song) {
    Edges edges = edgesOf(song.samples, song.rate);
    const Sound sound = Sound::measure(song.samples, song.rate);
    auto trusted = [&](double from, double to) {
        auto grid = gridOf(sound, from, to);
        return grid && grid->pulse.trust >= kTrust ? grid : nullptr;
    };
    Shape s;
    s.length = song.seconds();
    s.start = edges.start;
    s.end = edges.end;
    s.full_until = edges.full_until;
    if (auto whole = trusted(0, song.seconds())) {
        s.head = s.tail = whole;
    } else {
        s.head = trusted(edges.start, std::min(edges.start + kSide, edges.end));
        s.tail = trusted(std::max(edges.end - kSide, edges.start), edges.end);
    }
    s.levels = std::move(edges.levels);
    return s;
}

// MARK: - Regler (knobs.rs)

Lane Lane::still(float value) { Lane l; l.places = {{0, value}}; return l; }

Lane Lane::to(double time, float value) const {
    Lane l = *this;
    l.places.push_back({std::max(time, places.empty() ? 0.0 : places.back().first), value});
    return l;
}

Lane Lane::jump(double time, float value) const {
    const float now = places.empty() ? value : places.back().second;
    return to(time - 0.008, now).to(time, value);
}

Lane Lane::ease(double from, double until, float value) const {
    const float start = places.empty() ? value : places.back().second;
    Lane l = to(from, start);
    for (int step = 1; step <= 8; ++step) {
        const double part = double(step) / 8;
        const float smooth = float(part * part * (3 - 2 * part));
        l = l.to(from + (until - from) * part, start + (value - start) * smooth);
    }
    return l;
}

float Lane::at(double time) const {
    const auto next = std::upper_bound(places.begin(), places.end(), time, [](double t, const auto &p) { return t < p.first; });
    if (next == places.begin()) return places.empty() ? 0 : places.front().second;
    const auto before = next - 1;
    if (next == places.end()) return before->second;
    const double part = (time - before->first) / (next->first - before->first);
    return before->second + (next->second - before->second) * float(part);
}

Lane Lane::after(double time) const {
    Lane l;
    l.places.push_back({time, at(time)});
    for (const auto &p : places) if (p.first > time) l.places.push_back(p);
    return l;
}

Lane Lane::then(const Lane &rest) const {
    Lane l = *this;
    l.places.insert(l.places.end(), rest.places.begin(), rest.places.end());
    return l;
}

bool Lane::stays(float value) const {
    return std::all_of(places.begin(), places.end(), [value](const auto &p) { return p.second == value; });
}

namespace {

constexpr size_t kEvery = 16;

/// Geht über den Klang mit den zwei Werten eines Reglers: am Anfang und am Ende von je 16 Frames
template <class Each> void overLane(std::vector<float> &samples, size_t channels, uint32_t rate, const Lane &lane, Each each) {
    float now = lane.at(0);
    size_t index = 0;
    for (size_t start = 0; start < samples.size(); start += kEvery * channels, ++index) {
        const float next = lane.at(double((index + 1) * kEvery) / double(rate));
        each(start, std::min(kEvery * channels, samples.size() - start), now, next);
        now = next;
    }
}

void turnVolume(std::vector<float> &samples, size_t channels, uint32_t rate, const Lane &lane) {
    overLane(samples, channels, rate, lane, [&](size_t start, size_t count, float from, float to) {
        if (from == 1 && to == 1) return;
        for (size_t i = 0; i < count; ++i) samples[start + i] *= from + (to - from) * float(i / channels) / float(kEvery);
    });
}

float bassGain(float knob) {
    if (knob < 0) { const float x = std::max(1 + knob, 0.f); return x * x; }
    return std::pow(10.f, knob * 7 / 20);
}

/// Der Bass wird in beiden Richtungen gesucht – so lässt er sich wegnehmen, ohne dass sich sonst etwas ändert
void turnBass(std::vector<float> &samples, size_t channels, uint32_t rate, const Lane &lane) {
    const double g = std::tan(kTau / 2 * 280 / double(rate)), k = std::sqrt(2.0);
    const double a1 = 1 / (1 + g * (g + k)), a2 = g * a1, a3 = g * g * a1;
    const size_t frames = samples.size() / channels;
    std::vector<float> low(frames);
    auto pass = [&](double *state, double x) {
        const double v3 = x - state[1], band = a1 * state[0] + a2 * v3, deep = state[1] + a2 * state[0] + a3 * v3;
        state[0] = 2 * band - state[0];
        state[1] = 2 * deep - state[1];
        return deep;
    };
    for (size_t c = 0; c < channels; ++c) {
        double state[2] = {0, 0};
        for (size_t f = 0; f < frames; ++f) low[f] = float(pass(state, double(samples[f * channels + c])));
        double back[2] = {0, frames ? double(low.back()) : 0};
        for (size_t f = frames; f-- > 0;) low[f] = float(pass(back, double(low[f])));
        overLane(samples, channels, rate, lane, [&](size_t start, size_t count, float from, float to) {
            if (from == 0 && to == 0) return;
            const float a = bassGain(from), b = bassGain(to);
            for (size_t i = 0; i < count / channels; ++i) {
                const float gain = a + (b - a) * float(i) / float(kEvery);
                samples[start + i * channels + c] += (gain - 1) * low[start / channels + i];
            }
        });
    }
}

struct Half {
    float s0 = 0, s1 = 0;
    float pass(float x, const std::array<float, 4> &n, bool high) {
        const float v3 = x - s1, band = n[0] * s0 + n[1] * v3, low = s1 + n[1] * s0 + n[2] * v3;
        s0 = 2 * band - s0;
        s1 = 2 * low - s1;
        return high ? x - n[3] * band - low : low;
    }
};

void turnFilter(std::vector<float> &samples, size_t channels, uint32_t rate, const Lane &lane) {
    std::vector<std::array<Half, 2>> halves(channels);
    int wasHigh = -1;
    float wet = 0;
    overLane(samples, channels, rate, lane, [&](size_t start, size_t count, float from, float to) {
        if (from == 0 && to == 0) { wet = 0; wasHigh = -1; return; }
        const float knob = (from + to) * 0.5f, size = std::min(std::fabs(knob), 1.f);
        const bool high = knob > 0;
        float hz = high ? 20 * std::pow(350.f, size) : 20000 * std::pow(0.006f, size);
        hz = std::min(hz, float(rate) * 0.45f);
        const float g = std::tan(kPiF * hz / float(rate));
        std::array<std::array<float, 4>, 2> numbers;
        const float rings[2] = {0.54f, 2.4f};
        for (size_t h = 0; h < 2; ++h) {
            const float k = 1 / rings[h], a1 = 1 / (1 + g * (g + k));
            numbers[h] = {a1, g * a1, g * g * a1, k};
        }
        const float part = std::min(size / 0.07f, 1.f), goal = part * part * (3 - 2 * part);
        if (wasHigh != int(high)) {
            wasHigh = int(high);
            for (auto &h : halves) h = {};
            wet = 0;
        }
        for (size_t i = 0; i < count / channels; ++i) {
            const float w = wet + (goal - wet) * float(i + 1) / float(kEvery);
            for (size_t c = 0; c < channels; ++c) {
                float &sample = samples[start + i * channels + c];
                float sound = sample;
                for (size_t h = 0; h < 2; ++h) sound = halves[c][h].pass(sound, numbers[h], high);
                sample += (sound - sample) * w;
            }
        }
        wet = goal;
    });
}

void turn(std::vector<float> &samples, size_t channels, uint32_t rate, const Knobs &knobs) {
    if (!knobs.bass.stays(0)) turnBass(samples, channels, rate, knobs.bass);
    if (!knobs.filter.stays(0)) turnFilter(samples, channels, rate, knobs.filter);
    if (!knobs.volume.stays(1)) turnVolume(samples, channels, rate, knobs.volume);
}

} // namespace

// MARK: - Verlauf (stretch.rs)

double Path::at(double time) const {
    const double held = std::min(time, holds), after = limit(time - holds, 0.0, settles), rest = std::max(time - holds - settles, 0.0);
    double point = enters + held * speed + rest * ends + after * speed;
    if (settles > 0) point += (ends - speed) * after * after / (2 * settles);
    return point;
}

double Path::when(double point) const {
    const double all = holds + settles, beyond = point - at(all);
    if (beyond >= 0) return all + beyond / ends;
    double low = 0, high = all;
    for (int i = 0; i < 50; ++i) {
        const double middle = (low + high) * 0.5;
        if (at(middle) < point) low = middle; else high = middle;
    }
    return low;
}

double Path::pace(double time) const {
    if (time <= holds) return speed;
    return speed + (ends - speed) * std::min((time - holds) / std::max(settles, 1e-6), 1.0);
}

// MARK: - Planen (plan.rs)

namespace {

constexpr double kNear = 0.12, kStrange = 0.12, kSlowly = 0.008;
constexpr int64_t kTimes = 8;

std::array<double, 4> secondsOf(Length l) {
    switch (l) {
    case Length::brief: return {6, 8, 12, 16};
    case Length::medium: return {13, 17, 23, 29};
    case Length::extended: return {18, 26, 42, 56};
    }
    return {13, 17, 23, 29};
}
std::pair<double, double> fadeOf(Length l) {
    switch (l) {
    case Length::brief: return {5, 10};
    case Length::medium: return {8, 18};
    case Length::extended: return {10, 25};
    }
    return {8, 18};
}
std::optional<double> lengthWorth(Length l, double length, double heard) {
    const auto [least, enough, much, most] = secondsOf(l);
    if (length < least || length > most) return std::nullopt;
    const double tooShort = limit((enough - heard) / (enough - least), 0.0, 1.5), tooLong = std::max((length - much) / (most - much), 0.0);
    return 1.2 - 1.4 * tooShort - 1.6 * tooLong;
}

Bar silentBar() { Bar b; b.bass = b.middle = b.high = -40; return b; }
const Bar kSilent = silentBar();
using Held = std::optional<std::pair<int64_t, int64_t>>;

/// Ein Titel aus Sicht der Planung: Takte und was in ihnen gesungen wird
struct View {
    std::shared_ptr<const Grid> grid;
    std::shared_ptr<const std::vector<float>> voices;
    /// Musik vom Anfang, die sich vor dem Titel wiederholen lässt: erster Takt, Anzahl
    Held piece;
    int64_t begins = 0;
    double start = 0, full_until = 0, end = 0;

    View() = default;
    View(std::shared_ptr<const Grid> g, const Shape &shape, const Words *words)
        : grid(std::move(g)), start(shape.start), full_until(shape.full_until), end(shape.end) {
        auto v = std::make_shared<std::vector<float>>();
        for (size_t index = 0; index < grid->bars.size(); ++index) {
            const double from = grid->at(double(index)), to = grid->at(double(index) + 1);
            if (words) {
                double sung = 0;
                for (const auto &line : *words) sung += std::max(std::min(line.second, to) - std::max(line.first, from), 0.0);
                v->push_back(float(std::min(sung / (to - from) * 1.2, 1.0)));
            } else {
                v->push_back(grid->bars[index].middle > -6 ? 0.4f : 0.1f);
            }
        }
        voices = v;
        findPiece();
    }

    View from(int64_t bar) const { View v = *this; v.begins = bar; return v; }

    void findPiece() {
        const int64_t last = int64_t(grid->when(start + 60));
        piece = alone(0, 0, last);
        if (!piece) piece = pieceOf(0, 0, last, 1);
    }

    Held alone(int64_t near, int64_t from, int64_t to) const { return pieceOf(near, from, to, 0.2f); }

    Held pieceOf(int64_t near, int64_t from, int64_t to, float sung) const {
        auto plays = [&](int64_t at) {
            const Bar &own = bar(at);
            return voice(at) <= sung && std::max(own.middle, own.high) > -9 && own.beat > 0.35f;
        };
        for (int64_t lasting : {4, 2, 1}) {
            const int64_t first = near - (near - from) / lasting * lasting;
            Held best;
            for (int64_t s = std::max(first, from); s <= to - lasting; s += lasting) {
                bool all = true;
                for (int64_t b = s; all && b < s + lasting; ++b) all = plays(b);
                if (all && (!best || std::llabs(s - near) < std::llabs(best->first - near))) best = {{s, lasting}};
            }
            if (best) return best;
        }
        return std::nullopt;
    }

    /// Derselbe Titel, im halben Tempo gezählt
    View halved() const {
        const auto &all = grid->bars;
        auto seams = [&](size_t from) { float s = 0; for (size_t i = from; i < all.size(); i += 2) s += all[i].turn; return s; };
        const size_t first = seams(1) > seams(0) ? 1 : 0;
        auto g = std::make_shared<Grid>();
        auto v = std::make_shared<std::vector<float>>();
        for (size_t i = first; i + 1 < all.size(); i += 2) {
            const Bar &a = all[i], &b = all[i + 1];
            Bar m = a;
            m.bass = (a.bass + b.bass) * 0.5f;
            m.middle = (a.middle + b.middle) * 0.5f;
            m.high = (a.high + b.high) * 0.5f;
            m.beat = (a.beat + b.beat) * 0.5f;
            for (size_t n = 0; n < 12; ++n) m.notes[n] = (a.notes[n] + b.notes[n]) * 0.5f;
            g->bars.push_back(m);
            v->push_back(((*voices)[i] + (*voices)[i + 1]) * 0.5f);
        }
        g->pulse = {grid->pulse.beat * 2, grid->at(double(first)), grid->pulse.trust};
        View view = *this;
        view.grid = g;
        view.voices = v;
        view.findPiece();
        return view;
    }

    int64_t waits(int64_t at) const { return std::max<int64_t>(begins - at - (piece ? piece->second * kTimes : 0), 0); }
    /// −1 = nichts zu hören
    int64_t heard(int64_t index) const {
        const int64_t into = index - begins;
        if (into >= 0) return index;
        if (piece && waits(index) == 0) return piece->first + mod(into, piece->second);
        return -1;
    }
    const Bar &bar(int64_t index) const {
        const int64_t h = heard(index);
        return h >= 0 && h < int64_t(grid->bars.size()) ? grid->bars[size_t(h)] : kSilent;
    }
    float voice(int64_t index) const {
        const int64_t h = heard(index);
        return h >= 0 && h < int64_t(voices->size()) ? (*voices)[size_t(h)] : 0;
    }
    template <class Get> float mean(int64_t from, int64_t to, Get get) const {
        float sum = 0;
        for (int64_t i = from; i < to; ++i) sum += get(*this, i);
        return sum / float(std::max<int64_t>(to - from, 1));
    }
    double sungBefore(int64_t at) const {
        double sum = 0;
        for (int64_t i = 0; i < at; ++i) sum += double(voice(i));
        return sum * grid->bar();
    }
};

float voiceOf(const View &v, int64_t i) { return v.voice(i); }

std::pair<double, int> speeds(const Pulse &current, const Pulse &next) {
    const double ratio = next.beat / current.beat;
    const std::pair<double, int> all[] = {{ratio, 0}, {ratio * 2, 1}, {ratio * 0.5, 2}}; // 1 = nächster halb, 2 = laufender halb
    auto best = all[0];
    for (const auto &s : all) if (std::fabs(std::log(s.first)) < std::fabs(std::log(best.first))) best = s;
    return best;
}

float alike(const Notes &a, int64_t by, const Notes &b) {
    auto mean = [](const Notes &n) { float s = 0; for (float v : n) s += v; return s / 12; };
    const float first = mean(a), second = mean(b);
    float both = 0, one = 1e-9f, other = 1e-9f;
    for (int64_t note = 0; note < 12; ++note) {
        const float x = a[size_t(mod(note - by, 12))] - first, y = b[size_t(note)] - second;
        both += x * y;
        one += x * x;
        other += y * y;
    }
    return both / std::sqrt(one * other);
}

struct Idea {
    Style style = Style::swap;
    int64_t swap = 0, bars = 0, current = 0, next = 0, begins = 0;
    Held held;
    double worth = 0;
};

std::pair<float, int64_t> harmony(const View &old, const View &fresh, const Idea &idea) {
    const float sings = old.mean(idea.current + idea.swap, idea.current + idea.bars, voiceOf);
    const int64_t farthest = sings > 0.3f && !idea.held ? 1 : 2;
    auto together = [&](int64_t by) {
        float sum = 0, weight = 1e-6f;
        for (int64_t bar = 0; bar < idea.bars; ++bar) {
            const Bar &a = old.bar(idea.current + bar), &b = fresh.bar(idea.next + bar);
            const float heard = limit((std::min(a.middle, b.middle) + 14) / 10, 0.f, 1.f);
            sum += heard * alike(a.notes, by, b.notes);
            weight += heard;
        }
        return sum / weight * std::min(weight / 4, 1.f);
    };
    std::pair<float, int64_t> best{together(0), 0};
    for (int64_t by : {1, -1, 2, -2}) {
        if (std::llabs(by) > farthest) continue;
        const float found = together(by) - 0.12f * float(std::llabs(by));
        if (found > best.first) best = {found, by};
    }
    return best;
}

Path leading(int64_t swap, int64_t bars, double bar, double speed) {
    const double much = std::fabs(speed - 1);
    Path p;
    if (much <= kNear) { p.holds = double(swap) * bar; p.settles = std::max(much / kSlowly, 4 * bar); }
    else { p.holds = 0; p.settles = double(bars) * bar; }
    p.ends = 1 / speed;
    return p;
}

float gone(const View &v, int64_t at) {
    const Bar &b = v.bar(at);
    return limit((-7 - std::max(b.middle, b.bass)) / 6, 0.f, 1.f);
}
float empty(const View &v, int64_t at) {
    const float bass = std::max(v.bar(at).bass, v.bar(at + 1).bass - 3);
    return limit((-4 - bass) / 10, 0.f, 1.f);
}
float quiet(const View &v, int64_t at) { return limit((-5 - v.bar(at).middle) / 8, 0.f, 1.f); }

bool crowded(const View &old, int64_t current, const View &fresh, int64_t next, int64_t swap, int64_t bars) {
    return old.mean(current + swap, current + bars, voiceOf) > 0.3f && fresh.mean(next + swap, next + bars, voiceOf) > 0.45f;
}
bool hiddenBehind(const View &old, int64_t current, const View &fresh, int64_t next, int64_t swap) {
    return old.mean(current, current + swap, voiceOf) > 0.3f && fresh.mean(next, next + swap, voiceOf) > 0.3f;
}

float heardOf(const Idea &idea, const View &old, const View &fresh) {
    float sum = 0;
    for (int64_t bar = 0; bar < idea.bars; ++bar) {
        const float stays = idea.held && (idea.style == Style::loop || bar >= idea.swap) ? 1 : 1 - gone(old, idea.current + bar);
        const Bar &own = fresh.bar(idea.next + bar);
        const float shown = bar < idea.swap ? limit((std::max(own.middle, own.high) + 14) / 7, 0.f, 1.f) : 1;
        sum += stays * shown;
    }
    return sum;
}

std::pair<float, float> exposed(const Idea &idea, int64_t bar, bool hidden) {
    const float left = float(idea.bars - bar) / float(std::max<int64_t>(idea.bars - idea.swap, 1));
    const float done = float(bar) / float(idea.swap);
    switch (idea.style) {
    case Style::swap:
        if (bar < idea.swap) return hidden ? std::pair{1.f, 0.1f + 0.5f * (done * done * done)} : std::pair{1.f, 0.2f + 0.7f * done};
        if (idea.held) return {0, 1};
        return {std::min(0.35f + left, 1.f), 1};
    case Style::build:
        if (bar * 4 < idea.bars) return {bar < 2 ? 1.f : 0.2f, 0.6f};
        return {0.9f, 1};
    default: return {0.25f, 1};
    }
}

std::optional<double> worthOf(const Idea &idea, const View &old, const View &fresh, double speed) {
    const int64_t swap = idea.swap, bars = idea.bars, current = idea.current, next = idea.next;
    const int64_t swaps = current + swap, takes = next + swap;
    // Der Moment, auf den alles zuläuft: der nächste Titel in voller Stärke
    const int64_t arrives = idea.style == Style::build ? next + bars : takes, ends = current + bars;
    const Bar &drops = fresh.bar(arrives);
    if (arrives < 0) return std::nullopt;
    double worth = 1.8 * double(drops.drop) + 0.7 * double(drops.seam);
    worth -= 2.2 * double(fresh.mean(arrives, arrives + 8, empty));
    worth -= 0.8 * double(fresh.mean(arrives, arrives + 4, quiet));
    worth -= 0.8 * double(fresh.mean(arrives, arrives + 8, gone));

    const int64_t held = idea.style == Style::loop ? current : idea.held ? swaps : ends;
    const float missing = old.mean(current, std::max(std::min(held, swaps), current + 1), gone);
    if (missing > 0.6f) return std::nullopt;
    worth -= 3.0 * double(missing);
    switch (idea.style) {
    case Style::swap: {
        worth -= 1.6 * double(old.mean(current, swaps, empty));
        worth += 0.7 * double(old.bar(swaps).seam) + 0.3 * double(old.bar(swaps).turn);
        worth += 0.3 * double(old.bar(current).seam);
        worth -= fresh.begins > 0 ? 0.4 : 0;
        double over = 0;
        for (int64_t at = 0; at < bars - swap; ++at) over += double(old.voice(swaps + at) * (1 - fresh.voice(takes + at)));
        over /= double(limit<int64_t>(bars - swap, 4, 8));
        if (idea.held) {
            worth -= 0.4;
        } else if (crowded(old, current, fresh, next, swap, bars)) {
            if (bars - swap > 4) return std::nullopt;
        } else {
            worth -= 1.2 * double(old.mean(swaps, ends, gone));
            if (std::any_of(old.voices->begin(), old.voices->end(), [](float v) { return v > 0.5f; })) worth += 1.8 * std::min(over, 1.0);
        }
        break;
    }
    case Style::build: {
        const float before = fresh.mean(arrives - bars * 3 / 4, arrives, empty);
        if (drops.drop < 0.6f || before < 0.6f) return std::nullopt;
        worth -= 1.2 * double(fresh.mean(next + 1, next + swap, quiet));
        worth -= 1.2 * double(fresh.mean(next + swap, arrives, quiet));
        const float own = old.mean(current + swap, ends, empty) * old.bar(ends).drop;
        worth += 0.7 + 1.2 * double(own);
        worth += 0.4 * double(old.bar(current + swap).seam + old.bar(current).seam);
        worth -= 4.0 * double(old.mean(current + swap, ends, gone));
        break;
    }
    case Style::loop: {
        if (!idea.held) return std::nullopt;
        const auto [start, lasting] = *idea.held;
        worth -= 0.5 + 0.05 * double(bars) + (lasting < 4 ? 0.4 : 0.0);
        worth += 0.8 * double(old.bar(current).seam);
        worth -= 0.5 * double(old.voice(start));
        worth -= 1.0 * double(old.mean(start, start + lasting, empty));
        if (fresh.waits(next) * 4 > bars) return std::nullopt;
        const float shown = fresh.mean(next + bars / 4, next + bars, [](const View &v, int64_t at) { return 1 - gone(v, at); });
        worth += 1.6 * double(shown) - 1.2;
        break;
    }
    default: break;
    }
    worth += 1.1 * double(harmony(old, fresh, idea).first);

    // Zwei Stimmen zugleich und Worte, die man nicht versteht
    const double lasting = old.grid->bar();
    double both = 0, covered = 0, strange = 0;
    auto far = [](double s) { return std::max(std::fabs(s - 1) - kStrange, 0.0); };
    const bool hidden = hiddenBehind(old, current, fresh, next, swap);
    for (int64_t bar = 0; bar < bars; ++bar) {
        const auto [a, b] = exposed(idea, bar, hidden);
        const float sings = old.voice(current + bar), other = fresh.voice(next + bar);
        both += double(a * sings * b * other);
        if (bar < swap && next + bar >= fresh.begins) covered += double(other * (1 - b));
        const double part = double(bar) / double(bars);
        strange += double(a * sings) * far(1 + (1 / speed - 1) * part);
        strange += double(b * other) * far(speed + (1 - speed) * part);
    }
    worth -= 0.24 * both * lasting;
    worth -= 0.05 * covered * lasting;
    worth -= 0.6 * strange * lasting;
    // Die letzten Worte nicht mittendrin abschneiden
    if (held == ends && ends < int64_t(old.voices->size())) worth -= 0.5 * double(std::min(old.voice(ends - 1), old.voice(ends)));

    // Was niemand hören wird: das Ende des einen, der Anfang des anderen
    const double left = std::max(old.full_until - old.grid->at(double(held)), 0.0);
    auto unheard = [](double s, double free, double much) { return 0.025 * std::max(s - free, 0.0) + 0.08 * std::max(s - much, 0.0); };
    worth -= unheard(left, 12, 55);
    const int64_t enters = std::max(next, fresh.begins);
    const double skipped = std::max(fresh.grid->at(double(enters)) - fresh.start, 0.0);
    worth -= unheard(skipped, 4, 45) + 0.05 * fresh.sungBefore(enters);
    if (left > 95) return std::nullopt;
    return worth;
}

std::optional<Idea> ideas(const Request &request, const View &old, const View &fresh, double speed) {
    const double bar = old.grid->bar();
    struct Recipe { Style style; int64_t swap, bars; };
    static const Recipe recipes[] = {
        {Style::swap, 2, 4}, {Style::swap, 4, 6}, {Style::swap, 4, 8}, {Style::swap, 4, 12}, {Style::swap, 8, 10},
        {Style::swap, 8, 12}, {Style::swap, 8, 16}, {Style::swap, 8, 24}, {Style::swap, 12, 16}, {Style::swap, 12, 20},
        {Style::swap, 16, 20}, {Style::swap, 16, 24}, {Style::swap, 16, 32}, {Style::build, 4, 16}, {Style::build, 2, 8},
        {Style::loop, 4, 4}, {Style::loop, 8, 8}, {Style::loop, 12, 12}, {Style::loop, 16, 16},
    };
    // Das meiste eines Titels soll zu hören sein
    const double most = old.start + (old.end - old.start) * 0.55;
    const int64_t first = std::max(int64_t(std::ceil(old.grid->when(request.earliest))), int64_t(std::ceil(old.grid->when(most))));
    const int64_t last = int64_t(std::floor(old.grid->when(old.end)));
    const int64_t farthest = int64_t(fresh.grid->when(fresh.start + std::min((fresh.end - fresh.start) * 0.35, 80.0)));

    std::optional<Idea> best;
    for (const Recipe &r : recipes) {
        const double length = leading(r.swap, r.bars, bar, speed).when(double(r.bars) * bar);
        auto points = [&](float heard) {
            const double h = double(heard) / double(r.bars) * length;
            return lengthWorth(request.length, length * (r.style == Style::loop ? 1.3 : 1.0), h);
        };
        if (!points(0) || (r.style == Style::loop && length > 26)) continue;
        const double again = request.last && *request.last == r.style ? 0.4 : 0;
        for (int64_t current = first; current <= last; ++current) {
            Held loop, held;
            if (r.style == Style::loop) {
                loop = old.alone(current, std::max<int64_t>(current - 16, 0), current + 8);
                if (!loop) loop = {{current, 1}};
            } else if (r.style == Style::swap) {
                const int64_t swaps = current + r.swap;
                held = old.alone(swaps, std::max<int64_t>(current - 24, 0), swaps + 8);
            }
            for (int64_t next = -r.swap; next <= farthest; ++next) {
                Idea idea;
                idea.style = r.style;
                idea.swap = r.swap;
                idea.bars = r.bars;
                idea.current = current;
                idea.next = next;
                const int64_t takes = next + r.swap;
                std::optional<View> entered;
                if (r.style == Style::swap && takes > 0) entered = fresh.from(takes);
                auto consider = [&](Idea i) {
                    const View &v = entered && i.begins > 0 ? *entered : fresh;
                    const auto worth = worthOf(i, old, v, speed);
                    if (!worth) return;
                    i.worth = *worth + points(heardOf(i, old, v)).value_or(0) - again;
                    if (!best || i.worth > best->worth) best = i;
                };
                idea.held = loop;
                consider(idea);
                if (r.style != Style::swap) continue;
                Idea later = idea;
                later.begins = std::max<int64_t>(takes, 0);
                if (later.begins > 0) consider(later);
                if (held) {
                    idea.held = later.held = held;
                    consider(idea);
                    if (later.begins > 0) consider(later);
                }
            }
        }
    }
    // Schlechter als das: lieber überblenden
    if (best && best->worth > -1.5) return best;
    return std::nullopt;
}

// MARK: Handgriffe (moves.rs)

struct Moment {
    const View &old, &fresh;
    int64_t current, next, swap, bars;
    Held held;
    std::function<double(double)> time;

    template <class Get> float mean(int64_t from, int64_t to, Get get) const {
        float sum = 0;
        for (int64_t i = from; i < to; ++i) sum += get(i);
        return sum / float(std::max<int64_t>(to - from, 1));
    }
    float voices(int64_t from, int64_t to) const { return mean(from, to, [&](int64_t b) { return old.voice(current + b); }); }
};

/// Takte vor dem Beginn des nächsten Titels bestehen aus einem Stück von ihm, immer wieder
std::pair<std::vector<Cut>, int64_t> beginning(const Moment &m) {
    const View &v = m.fresh;
    const int64_t waits = v.waits(m.next), first = m.next + waits, begins = v.begins;
    if (!v.piece || first >= begins) return {{}, std::min(waits, m.swap)};
    const int64_t lasting = v.piece->second;
    auto at = [&](int64_t bar) { return v.grid->at(double(bar)); };
    std::vector<Cut> cuts;
    for (int64_t bar = first; bar < begins; ++bar) {
        if (bar != first && (bar - begins) % lasting != 0) continue;
        const int64_t h = v.heard(bar);
        if (h != -1) cuts.push_back({at(bar), at(h)});
    }
    cuts.push_back({at(begins), at(begins)});
    return {cuts, waits};
}

/// Der nächste Titel kommt ohne Bass, immer offener, und übernimmt den Bass; der alte bleibt dünner werdend darüber
Score swapScore(const Moment &m) {
    const auto &t = m.time;
    const double takes = double(m.swap), ends = double(m.bars);
    Knobs fresh;
    fresh.bass = Lane::still(-1).jump(t(takes), 0);
    auto [cuts, first] = beginning(m);
    const bool behind = hiddenBehind(m.old, m.current, m.fresh, m.next, m.swap);
    const float closed = behind ? -0.7f : -0.5f, half = behind ? -0.6f : -0.2f, full = behind ? 0.75f : 1.f;
    const double shown = double(m.swap - first);
    const float bright = m.mean(first, m.swap, [&](int64_t b) { return m.fresh.bar(m.next + b).high; });
    const float strong = m.mean(0, 4, [&](int64_t b) { return m.old.bar(m.current + b).bass; });
    const bool whole = shown >= takes && takes >= 8;
    if (whole && bright > -20 && strong > -8) {
        // Erst in Stücken, dann hinter einer Wand, die sich öffnet
        const double unit = takes >= 16 ? 2 : 1;
        Lane volume = Lane::still(1);
        for (double piece : {0.5, 1.5}) volume = volume.jump(t(piece * unit), 0).jump(t((piece + 0.5) * unit), 1);
        fresh.volume = volume.jump(t(2.5 * unit), 0).to(t(3.5 * unit), full).to(t(takes * 0.8), full).to(t(takes), 1);
        fresh.filter = Lane::still(0).to(t(2.5 * unit), 0).to(t(3.0 * unit), closed).to(t(takes * 0.65), half).to(t(takes), 0);
    } else if (whole && !behind && strong > -8) {
        // Ein Vorgeschmack, dann ganz hinter einer Wand, die sich öffnet
        fresh.volume = Lane::still(0).jump(t(1), 1).jump(t(2), 0).jump(t(3), 1);
        fresh.filter = Lane::still(0).to(t(2), 0).jump(t(3), -0.7f).to(t(takes * 0.65), half).to(t(takes), 0);
    } else {
        const double from = double(first);
        fresh.volume = Lane::still(0).to(t(from), 0).to(t(from + shown * 0.25), full).to(t(from + shown * 0.8), full).to(t(takes), 1);
        fresh.filter = Lane::still(closed).to(t(from), closed).to(t(from + shown * 0.5), half).to(t(takes), 0);
    }

    Knobs old;
    old.bass = Lane::still(0).jump(t(takes), -1);
    const float sings = m.voices(m.swap, m.bars);
    const double after = ends - takes;
    float rings = 0.6f;
    if (m.held || sings <= 0.3f) {
        old.filter = Lane::still(0).jump(t(takes), 0.33f).to(t(ends), 0.95f);
        old.volume = Lane::still(1).ease(t(ends - after * 0.35), t(ends), 0);
    } else if (crowded(m.old, m.current, m.fresh, m.next, m.swap, m.bars)) {
        old.filter = Lane::still(0).jump(t(takes), 0.45f).to(t(ends), 0.85f);
        old.volume = Lane::still(1).ease(t(takes + after * 0.25), t(ends), 0);
        rings = 0.8f;
    } else {
        // Seine Worte bleiben vorn, über dem Takt des nächsten
        old.filter = Lane::still(0).jump(t(takes), 0.25f).to(t(ends - after * 0.3), 0.45f).to(t(ends), 0.8f);
        old.volume = Lane::still(1).ease(t(ends - 1), t(ends), 0);
    }
    old.reverb = Lane::still(0).to(t(ends - after * 0.4), 0).to(t(ends - 0.25), rings);
    // Ein Atemzug, bevor der nächste Titel voll einsetzt
    const bool falls = m.fresh.bar(m.next + m.swap).drop > 0.6f;
    if (falls && m.old.voice(m.current + m.swap - 1) < 0.4f) {
        const double breath = takes - 0.25;
        const Lane rest = old.volume.after(t(takes)), room = old.reverb.after(t(takes));
        old.volume = Lane::still(1).jump(t(breath), 0).jump(t(takes), 1).then(rest);
        old.reverb = Lane::still(0).to(t(breath - 0.5), 0).to(t(breath), 0.5f).to(t(takes), 0).then(room);
    }
    Score s;
    s.knobs[0] = old;
    s.knobs[1] = fresh;
    if (m.held)
        for (int64_t bar = m.current + m.swap; bar < m.current + m.bars; bar += m.held->second)
            s.cuts[0].push_back({m.old.grid->at(double(bar)), m.old.grid->at(double(m.held->first))});
    s.cuts[1] = std::move(cuts);
    return s;
}

/// Der alte Titel wird abgeschnitten, nur sein Hall bleibt; er kommt ohne Bass zurück und beide steigen bis zum Einsatz
Score buildScore(const Moment &m) {
    const double unit = double(m.bars) / 16;
    auto t = [&](double bar) { return m.time(bar * unit); };
    Knobs old, fresh;
    old.volume = Lane::still(1).jump(t(1.5), 0).jump(t(4), 1).ease(t(15.5), t(16), 0);
    old.bass = Lane::still(0).jump(t(4), -1);
    old.filter = Lane::still(0).to(t(1.5), 0).to(t(2), -1).jump(t(4), -0.66f).to(t(16), 0.55f);
    old.reverb = Lane::still(0).to(t(1.5), 0.7f).to(t(4), 0).to(t(15.5), 1);
    fresh.volume = Lane::still(0).jump(t(1.5), 1);
    fresh.bass = Lane::still(-1).jump(t(4), 1).to(t(16), 0);
    fresh.filter = Lane::still(-0.7f).to(t(1.5), -0.7f).to(t(2), 0);
    const float alone = m.mean(1, m.swap, [&](int64_t b) { return m.fresh.bar(m.next + b).middle; });
    if (alone < -3) {
        old.volume = Lane::still(1).ease(t(15.5), t(16), 0);
        old.filter = Lane::still(0).to(t(4), -0.66f).to(t(16), 0.55f);
        old.reverb = Lane::still(0).to(t(2), 0).to(t(4), 0.35f).to(t(8), 0.1f).to(t(15.5), 1);
        fresh.volume = Lane::still(0).to(t(2), 1);
        fresh.filter = Lane::still(0);
    }
    Score s;
    s.knobs[0] = old;
    s.knobs[1] = fresh;
    return s;
}

/// Einige Takte des alten Titels immer wieder, dann immer kürzere Stücke, bis der nächste übernimmt
Score loopScore(const Moment &m) {
    const auto &t = m.time;
    const double ends = double(m.bars);
    const auto [start, lasting] = m.held.value_or(std::pair<int64_t, int64_t>{m.current, 1});
    std::vector<Cut> cuts;
    double bar = 0;
    while (bar < ends) {
        cuts.push_back({m.old.grid->at(double(m.current) + bar), m.old.grid->at(double(start))});
        const double left = ends - bar;
        bar += left > ends * 0.5 ? std::min(double(lasting), left - ends * 0.5)
            : left > ends * 0.25 ? 1.0 : left > ends * 0.125 ? 0.5 : left > 0.5 ? 0.25 : 0.125;
    }
    int64_t strong = m.bars;
    for (int64_t b = 2; b < m.bars; ++b) if (m.fresh.bar(m.next + b).bass > -8) { strong = b; break; }
    const double thins = std::min(std::max(double(strong), ends * 0.25), ends * 0.75);
    Knobs old, fresh;
    old.volume = Lane::still(1).jump(t(ends), 0);
    old.bass = Lane::still(0).jump(t(thins), -1);
    old.filter = Lane::still(0).ease(t(ends * 0.45), t(ends), 0.8f);
    old.reverb = Lane::still(0).to(t(ends * 0.4), 0).to(t(ends - 0.25), 0.9f);
    // Bei anderem Tempo wartet der nächste, bis beide näher sind
    const bool far = std::fabs((t(1) - t(0)) / (t(ends) - t(ends - 1)) - 1) > 0.12;
    auto [pieces, first] = beginning(m);
    const double waits = std::max(double(first), far ? ends * 0.2 : 0.0), opens = waits + (far ? ends * 0.4 : 2.0);
    fresh.bass = Lane::still(-1).jump(t(thins), 0);
    fresh.volume = Lane::still(0).to(t(waits), 0).to(t(waits + 1), 1);
    fresh.filter = Lane::still(-0.5f).to(t(waits), -0.5f).to(t(opens), 0);
    Score s;
    s.knobs[0] = old;
    s.knobs[1] = fresh;
    s.cuts[0] = std::move(cuts);
    s.cuts[1] = std::move(pieces);
    return s;
}

Score fadeScore(double length, bool rings, bool beats) {
    Score s;
    Knobs &old = s.knobs[0], &fresh = s.knobs[1];
    if (length < 4) {
        old.volume = Lane::still(1).ease(0, length, 0);
        fresh.volume = Lane::still(0).to(length * 0.5, 1);
        return s;
    }
    old.volume = Lane::still(1).ease(length * 0.35, length, 0);
    old.filter = Lane::still(0).to(length * 0.3, 0).to(length, 0.5f);
    old.reverb = Lane::still(0).to(length * 0.3, 0).to(length * 0.9, rings ? 0.7f : 0.4f);
    old.echo = Lane::still(0).to(length * 0.4, 0).to(length * 0.7, rings && beats ? 0.4f : 0.f);
    fresh.volume = Lane::still(0).ease(0, length * 0.55, 1);
    fresh.filter = Lane::still(-0.55f).to(length * 0.55, 0);
    return s;
}

std::pair<Mix, Score> made(const Idea &idea, const Request &request, const View &old, const View &fresh, double speed) {
    const double bar = old.grid->bar(), leaves = old.grid->at(double(idea.current)), enters = fresh.grid->at(double(idea.next));
    Path leaving = leading(idea.swap, idea.bars, bar, speed);
    leaving.enters = leaves;
    Path path = leaving;
    path.enters = enters;
    path.speed = speed;
    path.ends = 1;
    auto time = [=](double bars) { return leaving.when(leaves + bars * bar); };
    Mix mix;
    mix.style = idea.style;
    mix.bars = int(idea.bars);
    mix.leaves = leaves;
    mix.length = time(double(idea.bars));
    mix.swap = time(double(idea.style == Style::build ? idea.bars : idea.swap));
    mix.leaving = leaving;
    mix.path = path;
    mix.tempo = {{60 / old.grid->pulse.beat, 60 / fresh.grid->pulse.beat}};
    const int64_t shift = harmony(old, fresh, idea).second;
    const Moment moment{old, fresh, idea.current, idea.next, idea.swap, idea.bars, idea.held, time};
    Score score = idea.style == Style::build ? buildScore(moment) : idea.style == Style::loop ? loopScore(moment) : swapScore(moment);
    score.shift = double(shift);
    score.echo = time(0.75 / 4);
    score.louder = request.next->usual() - request.current->usual();
    return {mix, score};
}

Mix simpleMix(Style style, double leaves, double length, double enters) {
    Mix m;
    m.style = style;
    m.leaves = leaves;
    m.length = length;
    m.swap = length * 0.5;
    m.leaving.enters = leaves;
    m.path.enters = enters;
    return m;
}

std::pair<Mix, Score> joined(const Request &request) {
    const double length = 0.03;
    Score s;
    s.knobs[0].volume = Lane::still(1).to(length, 0);
    s.knobs[1].volume = Lane::still(0).to(length, 1);
    return {simpleMix(Style::joined, request.current->end - length, length, request.next->start), s};
}

std::pair<Mix, Score> faded(const Request &request) {
    const Shape &old = *request.current, &fresh = *request.next;
    const double end = old.end, full = old.full_until;
    // Musik ohne Worte am Ende des einen und am Anfang des anderen gehört ganz dem Übergang
    const auto *w = request.current_words, *n = request.next_words;
    const double after = w && !w->empty() ? end - w->back().second : 5;
    const double before = n && !n->empty() ? n->front().first - fresh.start : 4;
    const auto [least, most] = fadeOf(request.length);
    double length = limit(std::max(std::max(after, 0.0) + std::max(before, 0.0), end - full + 1), least, most);
    double leaves = std::max(end - length, std::min(request.earliest, end - 1)), echo = 0;
    if (old.tail && old.tail->pulse.trust >= kTrust) {
        const Pulse &pulse = old.tail->pulse;
        const double near = pulse.bar + std::round((leaves - pulse.bar) / pulse.beat) * pulse.beat;
        if (near >= request.earliest && end - near > 0.8) leaves = near;
        echo = pulse.beat * 0.75;
    }
    length = end - leaves;
    Score score = fadeScore(length, after < 3 && end - full < 2, echo > 0);
    score.echo = echo;
    score.louder = fresh.usual() - old.usual();
    return {simpleMix(Style::fade, leaves, length, fresh.start), score};
}

std::optional<std::pair<Mix, Score>> onTheBeat(const Request &request) {
    auto trusted = [](const std::shared_ptr<const Grid> &g) { return g && g->pulse.trust >= kTrust && g->bars.size() > 8; };
    if (!trusted(request.current->tail) || !trusted(request.next->head)) return std::nullopt;
    View old(request.current->tail, *request.current, request.current_words);
    View fresh(request.next->head, *request.next, request.next_words);
    const auto [speed, half] = speeds(old.grid->pulse, fresh.grid->pulse);
    if (half == 2) old = old.halved();
    if (half == 1) fresh = fresh.halved();
    const auto best = ideas(request, old, fresh, speed);
    if (!best) return std::nullopt;
    return made(*best, request, old, fresh.from(best->begins), speed);
}

} // namespace

std::optional<std::pair<Mix, Score>> plan(const Request &request) {
    std::optional<std::pair<Mix, Score>> result;
    if (request.untouched) result = joined(request);
    else if (!(result = onTheBeat(request))) result = faded(request);
    if (result->first.leaves < request.earliest) return std::nullopt;
    return result;
}

// MARK: - Klang des Übergangs (song.rs, stretch.rs, room.rs, render.rs)

namespace {

constexpr double kRings = 4.5;
constexpr float kRoom = 0.9f, kKept = 0.66f;

/// Ein Titel mit seinen Sprüngen
struct Song {
    const float *samples;
    int64_t frames, from, join;
    int channels;
    std::vector<std::pair<int64_t, int64_t>> cuts;

    Song(const Piece &piece, int ch, uint32_t rate, const std::vector<Cut> &list)
        : samples(piece.samples), frames(int64_t(piece.frames)), from(piece.from), join(int64_t(rate) / 125), channels(ch) {
        for (const Cut &c : list) cuts.push_back({std::llround(c.at * double(rate)), std::llround(c.from * double(rate))});
    }
    float raw(int64_t frame, int channel) const { return frame >= 0 && frame < frames ? samples[frame * channels + channel] : 0; }
    float sample(int64_t frame, int channel) const {
        if (cuts.empty()) return raw(frame - from, channel);
        const size_t passed = size_t(std::partition_point(cuts.begin(), cuts.end(), [frame](const auto &c) { return c.first <= frame; }) - cuts.begin());
        const int64_t place = passed ? cuts[passed - 1].second + frame - cuts[passed - 1].first : frame;
        const float sound = raw(place - from, channel);
        // Was verlassen wird, geht in das über, was vor dem Ziel liegt – so ist das Ziel selbst ganz zu hören
        if (passed < cuts.size() && cuts[passed].first - frame <= join) {
            const int64_t left = cuts[passed].first - frame;
            const float before = raw(cuts[passed].second - left - from, channel);
            return sound + (before - sound) * (1 - float(left) / float(join));
        }
        return sound;
    }
    float between(double place, int channel) const {
        const double frame = std::floor(place);
        const float part = float(place - frame);
        const int64_t f = int64_t(frame);
        if (part == 0) return sample(f, channel);
        const float a = sample(f - 1, channel), b = sample(f, channel), c = sample(f + 1, channel), d = sample(f + 2, channel);
        const float slope = 0.5f * (c - a), square = a - 2.5f * b + 2 * c - 0.5f * d, cube = 0.5f * (d - a) + 1.5f * (b - c);
        return ((cube * part + square) * part + slope) * part + b;
    }
};

/// Stelle nahe `wanted`, an der der Klang dem bei `place` am ähnlichsten ist
int64_t bestPlace(const Song &song, uint32_t rate, int64_t place, int64_t wanted, int64_t reach, int64_t join) {
    const int64_t every = std::max<int64_t>(int64_t(rate) / 11025, 1);
    auto mono = [&](int64_t frame) { float s = 0; for (int c = 0; c < song.channels; ++c) s += song.sample(frame, c); return s; };
    std::vector<float> model(size_t(join * 2 / every));
    for (size_t i = 0; i < model.size(); ++i) model[i] = mono(place + int64_t(i) * every);
    auto likeness = [&](int64_t target) {
        float product = 0, power = 1e-9f;
        for (size_t i = 0; i < model.size(); ++i) {
            const float other = mono(target + int64_t(i) * every);
            product += model[i] * other;
            power += other * other;
        }
        return product / std::sqrt(power);
    };
    int64_t found = wanted;
    float most = -std::numeric_limits<float>::max();
    auto consider = [&](int64_t p) { const float v = likeness(p); if (v > most) { most = v; found = p; } };
    for (int64_t i = -(reach / every); i <= reach / every; ++i) consider(wanted + i * every);
    const int64_t rough = found;
    found = wanted;
    most = -std::numeric_limits<float>::max();
    for (int64_t p = rough - every; p <= rough + every; ++p) consider(p);
    return found;
}

/// Tempo und Tonhöhe getrennt ändern: abspielen, wie es ist, und ab und zu ein paar Millisekunden springen
std::pair<std::vector<float>, int64_t> alongPath(const Song &song, uint32_t rate, const Path &path,
                                                 const std::function<double(double)> &pitch, int64_t total) {
    const double hz = double(rate);
    const int64_t join = std::llround(0.012 * hz), reach = std::llround(0.011 * hz);
    const double loose = 0.008 * hz;
    const int channels = song.channels;
    std::vector<float> out;
    out.reserve(size_t(total) * size_t(channels));
    double place = std::round(path.enters * hz);
    int64_t done = 0;
    while (done < total) {
        const double time = double(done) / hz, ratio = pitch(time), wanted = path.at(time) * hz;
        const bool far = std::fabs(wanted - place) > loose;
        const bool between = ratio == 1 && place != std::trunc(place);
        if ((far || between) && done + join < total) {
            const double target = far ? double(bestPlace(song, rate, std::llround(place), std::llround(wanted), reach, join)) : std::round(place);
            for (int64_t i = 0; i < join; ++i) {
                const float into = (float(i) + 0.5f) / float(join);
                const double ahead = double(i) * ratio;
                for (int c = 0; c < channels; ++c) {
                    const float old = song.between(place + ahead, c), fresh = song.between(target + ahead, c);
                    out.push_back(old + (fresh - old) * into);
                }
            }
            place = target + double(join) * ratio;
            done += join;
        } else {
            const int64_t step = std::min(join, total - done);
            for (int64_t i = 0; i < step; ++i)
                for (int c = 0; c < channels; ++c) out.push_back(song.between(place + double(i) * ratio, c));
            place += double(step) * ratio;
            done += step;
        }
    }
    return {std::move(out), std::llround(place)};
}

/// Antwort eines großen Raums auf ein einzelnes Klatschen, je Ohr verschieden
std::vector<float> roomAnswer(size_t channel, uint32_t rate) {
    const float hz = float(rate);
    uint32_t state = 0x2545f491u * uint32_t(channel * 2 + 1);
    auto noise = [&] {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        return float(state) / float(UINT32_MAX) * 2 - 1;
    };
    const float low = 1 - std::exp(-2 * kPiF * 170 / hz);
    float soft = 0, deep = 0, deeper = 0;
    std::vector<float> answer(size_t(kRings * double(rate)));
    for (size_t i = 0; i < answer.size(); ++i) {
        const float time = float(i) / hz, open = 2200 + 11000 * std::exp(-time * 1.6f);
        soft += (1 - std::exp(-2 * kPiF * open / hz)) * (noise() - soft);
        deep += low * (soft - deep);
        const float thin = soft - deep;
        deeper += low * (thin - deeper);
        const float comes = limit((time - 0.012f) / 0.03f, 0.f, 1.f), ends = std::min((float(kRings) - time) / 0.5f, 1.f);
        answer[i] = (thin - deeper) * std::pow(10.f, -3 * time / 4.2f) * comes * ends;
    }
    float power = 0;
    for (float x : answer) power += x * x;
    const float gain = 1 / std::sqrt(std::max(power, 1e-9f));
    for (float &x : answer) x *= gain;
    return answer;
}

/// Faltung über FFT
std::vector<float> throughRoom(const std::vector<float> &sound, const std::vector<float> &answer) {
    size_t size = 1;
    while (size < answer.size() * 2) size <<= 1;
    const size_t step = size - answer.size();
    RealFFT fft(size);
    std::vector<float> part(size, 0.f);
    std::copy(answer.begin(), answer.end(), part.begin());
    fft.forward(part.data());
    const std::vector<float> re = fft.re, im = fft.im;
    std::vector<float> out(sound.size(), 0.f);
    const float scale = 1 / (4 * float(size));
    for (size_t from = 0; from < sound.size(); from += step) {
        const size_t count = std::min(step, sound.size() - from);
        if (std::all_of(sound.begin() + int64_t(from), sound.begin() + int64_t(from + count), [](float x) { return x == 0; })) continue;
        std::fill(part.begin(), part.end(), 0.f);
        std::copy_n(sound.begin() + int64_t(from), count, part.begin());
        fft.forward(part.data());
        // Stelle 0 ist gepackt: Gleichanteil und Nyquist getrennt
        fft.re[0] *= re[0];
        fft.im[0] *= im[0];
        for (size_t i = 1; i < size / 2; ++i) {
            const float a = fft.re[i], b = fft.im[i];
            fft.re[i] = a * re[i] - b * im[i];
            fft.im[i] = a * im[i] + b * re[i];
        }
        fft.backward(part.data());
        for (size_t i = 0; i < size && from + i < out.size(); ++i) out[from + i] += part[i] * scale;
    }
    return out;
}

std::vector<float> room(const std::vector<float> &sent, size_t channels, uint32_t rate) {
    std::vector<float> out(sent.size(), 0.f);
    std::vector<std::thread> threads;
    for (size_t c = 0; c < channels; ++c)
        threads.emplace_back([&, c] {
            std::vector<float> own(sent.size() / channels);
            for (size_t i = 0; i < own.size(); ++i) own[i] = sent[i * channels + c];
            const auto heard = throughRoom(own, roomAnswer(c, rate));
            for (size_t i = 0; i < heard.size(); ++i) out[i * channels + c] = heard[i];
        });
    for (auto &t : threads) t.join();
    return out;
}

/// Wie laut etwas alle paar Hundertstel ist
struct Loudness {
    static constexpr double step = 0.05;
    static constexpr size_t around = 12;
    std::vector<float> values;

    static Loudness of(const std::vector<float> &samples, size_t channels, uint32_t rate) {
        const size_t size = size_t(double(rate) * step) * channels;
        std::vector<float> powers;
        for (size_t from = 0; from < samples.size(); from += size) {
            const size_t to = std::min(from + size, samples.size());
            float sum = 0;
            for (size_t i = from; i < to; ++i) sum += samples[i] * samples[i];
            powers.push_back(sum / float(to - from));
        }
        Loudness l;
        for (size_t index = 0; index < powers.size(); ++index) {
            const size_t from = index > around ? index - around : 0, to = std::min(index + around + 1, powers.size());
            float sum = 0;
            for (size_t i = from; i < to; ++i) sum += powers[i];
            l.values.push_back(sum / float(to - from));
        }
        return l;
    }
    /// Senkt nach und nach die Stellen, an denen `made` lauter ist als die Titel für sich
    void keep(std::vector<float> &made, size_t channels, uint32_t rate) const {
        const Loudness own = of(made, channels, rate);
        const size_t last = own.values.empty() ? 0 : own.values.size() - 1;
        Knobs knobs;
        knobs.volume = {};
        for (size_t i = 0; i < std::min(own.values.size(), values.size()); ++i) {
            float gain = limit(std::sqrt(values[i] * 1.2f / std::max(own.values[i], 1e-9f)), 0.4f, 1.f);
            gain = 1 + (gain - 1) * std::min(float(std::min(i, last - i)) / 12, 1.f);
            knobs.volume.places.push_back({(double(i) + 0.5) * step, gain});
        }
        turn(made, channels, rate, knobs);
    }
};

std::array<Lane, 2> trims(const Mix &mix, float louder) {
    louder = limit(louder, -8.f, 8.f);
    if (std::fabs(louder) < 0.5f) return {Lane::still(1), Lane::still(1)};
    auto gain = [](float db) { return std::pow(10.f, db / 20); };
    Lane old = Lane::still(1), fresh = Lane::still(gain(-louder));
    for (int step = 1; step <= 24; ++step) {
        const float part = float(step) / 24;
        const double time = mix.length * double(part);
        old = old.to(time, gain(louder * part));
        fresh = fresh.to(time, gain(louder * (part - 1)));
    }
    return {old, fresh.to(mix.length, 1)};
}

bool silent(const Score &s, Lane Knobs::*lane) { return (s.knobs[0].*lane).stays(0) && (s.knobs[1].*lane).stays(0); }

std::vector<float> sentTo(const std::vector<float> &old, const std::vector<float> &fresh, size_t channels, uint32_t rate,
                          const Score &score, Lane Knobs::*which) {
    std::vector<float> sum(old.size(), 0.f);
    for (int k = 0; k < 2; ++k) {
        const Lane &lane = score.knobs[k].*which;
        if (lane.stays(0)) continue;
        const auto &samples = k ? fresh : old;
        for (size_t frame = 0; frame < sum.size() / channels; ++frame) {
            const float part = limit(lane.at(double(frame) / double(rate)), 0.f, 1.f);
            if (part <= 0) continue;
            const float gain = std::sin(part * kPiF / 2);
            for (size_t c = 0; c < channels; ++c) sum[frame * channels + c] += samples[frame * channels + c] * gain;
        }
    }
    return sum;
}

void addEcho(const std::vector<float> &sent, size_t channels, uint32_t rate, double delay, std::vector<float> &made) {
    const float hz = float(rate);
    auto share = [hz](float at) { return 1 - std::exp(-2 * kPiF * at / hz); };
    const float low = share(220), high = share(4500);
    const size_t back = size_t(std::max<int64_t>(std::llround(delay * double(rate)), 1)) * channels;
    std::vector<float> line(back, 0.f);
    std::vector<std::array<float, 2>> state(channels, {0.f, 0.f});
    for (size_t i = 0; i < sent.size(); ++i) {
        const float heard = line[i % back];
        auto &s = state[i % channels];
        s[0] += high * (heard - s[0]);
        s[1] += low * (s[0] - s[1]);
        line[i % back] = sent[i] + (s[0] - s[1]) * kKept;
        made[i] += heard * 0.8f;
    }
}

/// Senkt die wenigen Stellen, an denen zwei Titel zusammen zu laut sind
void keepBelowFull(std::vector<float> &samples, size_t channels, uint32_t rate) {
    constexpr float top = 0.98f;
    const size_t block = std::max<size_t>(rate / 200, 1) * channels;
    std::vector<float> gains;
    bool fine = true;
    for (size_t from = 0; from < samples.size(); from += block) {
        float peak = top;
        for (size_t i = from; i < std::min(from + block, samples.size()); ++i) peak = std::max(peak, std::fabs(samples[i]));
        gains.push_back(top / peak);
        fine = fine && gains.back() >= 1;
    }
    if (fine) return;
    for (size_t i = 1; i < gains.size(); ++i) gains[i] = std::min(gains[i], gains[i - 1] + 0.01f);
    for (size_t i = gains.size() - 1; i-- > 0;) gains[i] = std::min(gains[i], gains[i + 1] + 0.05f);
    auto edge = [&](size_t i) { return std::min(i ? gains[i - 1] : 1.f, i < gains.size() ? gains[i] : 1.f); };
    for (size_t index = 0; index * block < samples.size(); ++index) {
        const size_t from = index * block, count = std::min(block, samples.size() - from);
        const float a = edge(index), b = edge(index + 1);
        for (size_t i = 0; i < count; ++i) samples[from + i] *= a + (b - a) * float(i) / float(count);
    }
}

} // namespace

double Score::lasts(const Mix &mix) const {
    const double rings = silent(*this, &Knobs::reverb) && silent(*this, &Knobs::echo) ? 0 : kRings;
    return std::max(mix.length + rings, mix.path.settled());
}

std::array<std::pair<double, double>, 2> Score::parts(const Mix &mix) const {
    std::array<std::pair<double, double>, 2> out;
    for (size_t index = 0; index < 2; ++index) {
        const Path &path = index ? mix.path : mix.leaving;
        const double from = path.at(0), to = path.at(index ? lasts(mix) : mix.length);
        const auto &list = cuts[index];
        double low = std::numeric_limits<double>::max(), high = -low;
        auto add = [&](double a, double b) { low = std::min(low, a); high = std::max(high, b); };
        const double first = list.empty() ? to : std::min(list.front().at, to);
        if (first > from) add(from, first);
        for (size_t i = 0; i < list.size(); ++i) {
            const double next = i + 1 < list.size() ? std::min(list[i + 1].at, to) : to;
            if (next > list[i].at) add(list[i].from, list[i].from + next - list[i].at);
        }
        out[index] = {low, high};
    }
    return out;
}

Rendered render(const Piece &current, const Piece &next, int channelCount, uint32_t rate, const Mix &mix, const Score &score) {
    const double hz = double(rate);
    const size_t channels = size_t(channelCount);
    auto count = [hz](double seconds) { return std::llround(seconds * hz); };
    const int64_t frames = std::max<int64_t>(count(mix.length), 1), whole = std::max(count(score.lasts(mix)), frames);
    const bool dry = silent(score, &Knobs::reverb), still = silent(score, &Knobs::echo);

    auto pitches = [&](double time) -> std::pair<double, double> {
        if (score.shift == 0) return {1, 1};
        const double glide = std::min(2.0, mix.swap);
        double part = limit((time - mix.swap) / glide + 1, 0.0, 1.0);
        part = part * part * (3 - 2 * part);
        auto by = [](double tones) { return tones == 0 ? 1.0 : std::pow(2.0, tones / 12); };
        return {by(score.shift * part), by(score.shift * (part - 1))};
    };
    // Jeder Titel für sich, im Tempo und in der Tonart des Übergangs
    const Song leaving(current, channelCount, rate, score.cuts[0]), coming(next, channelCount, rate, score.cuts[1]);
    std::vector<float> old, fresh;
    int64_t place = 0;
    std::thread other([&] {
        auto r = alongPath(coming, rate, mix.path, [&](double t) { return pitches(t).second; }, whole);
        fresh = std::move(r.first);
        place = r.second;
    });
    Path path = mix.leaving;
    path.enters = double(count(mix.leaves)) / hz;
    old = alongPath(leaving, rate, path, [&](double t) { return pitches(t).first; }, frames).first;
    other.join();
    old.resize(size_t(whole) * channels, 0.f);

    // Beide gleich laut, dann die Handgriffe
    const auto trim = trims(mix, score.louder);
    auto each = [&](std::vector<float> &samples, const Lane &lane, const Knobs &knobs) {
        Knobs t;
        t.volume = lane;
        turn(samples, channels, rate, t);
        Loudness own = Loudness::of(samples, channels, rate);
        turn(samples, channels, rate, knobs);
        return own;
    };
    Loudness loudest, second;
    std::thread hands([&] { second = each(fresh, trim[1], score.knobs[1]); });
    loudest = each(old, trim[0], score.knobs[0]);
    hands.join();
    for (size_t i = 0; i < std::min(loudest.values.size(), second.values.size()); ++i)
        loudest.values[i] = std::max(loudest.values[i], second.values[i]);

    std::vector<float> made(size_t(whole) * channels, 0.f);
    if (!dry) {
        made = room(sentTo(old, fresh, channels, rate, score, &Knobs::reverb), channels, rate);
        for (float &x : made) x *= kRoom;
    }
    if (!still) addEcho(sentTo(old, fresh, channels, rate, score, &Knobs::echo), channels, rate, score.echo, made);
    if (!(dry && still)) {
        const double gone = std::max(double(whole) / hz, 1.0);
        Knobs fade;
        fade.volume = Lane::still(1).to(gone - 1, 1).to(gone, 0);
        turn(made, channels, rate, fade);
    }
    for (size_t i = 0; i < made.size(); ++i) made[i] += old[i] + fresh[i];
    loudest.keep(made, channels, rate);
    keepBelowFull(made, channels, rate);
    return {std::move(made), std::max<int64_t>(place, 0)};
}

} // namespace ht::mix
