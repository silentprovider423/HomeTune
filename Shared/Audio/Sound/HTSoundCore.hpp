// Klang-Rechenkern: Equalizer, Hall, Begrenzer, Lautheitsmessung (reines C++, ohne Apple-Bibliotheken).
//
// Equalizer, Hall und Begrenzer sind eine C++-Portierung aus „apple-music-rust“ 0.2.4 (MIT/Apache-2.0,
// https://github.com/cheditx/apple-music-rust, crates/am-audio: tone.rs, effect.rs, limiter.rs), siehe
// Vendor/apple-music-rust. Die Lautheitsmessung folgt ITU-R BS.1770-4.
#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <optional>
#include <vector>

namespace ht {

constexpr int kBands = 10;
constexpr int kMostPoints = 24;
constexpr double kPi = 3.14159265358979323846;
constexpr double kTau = 2 * kPi;
constexpr float kFrequencies[kBands] = {32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000};
constexpr float kMostGain = 12;       // Regler
constexpr float kMostPointGain = 24;  // einzelner Filter
constexpr float kBandQ = 1.41421356f;

enum class Kind : int { peak = 0, lowShelf, highShelf, lowPass, highPass, notch };

struct EqPoint {
    bool on = true;
    Kind kind = Kind::peak;
    float frequency = 1000, gain = 0, q = 1;

    bool hasGain() const { return kind == Kind::peak || kind == Kind::lowShelf || kind == Kind::highShelf; }

    EqPoint sane() const {
        auto within = [](float v, float lo, float hi, float usual) { return std::isfinite(v) ? std::clamp(v, lo, hi) : usual; };
        EqPoint p = *this;
        p.frequency = within(frequency, 20, 20000, 1000);
        p.gain = within(gain, -kMostPointGain, kMostPointGain, 0);
        p.q = within(q, 0.1f, 20, 1);
        return p;
    }
};

/// Ein Filter zweiter Ordnung. `active == false`: tut nichts.
struct Filter {
    double b[3] = {1, 0, 0};
    double a[2] = {0, 0};
    bool active = false;

    static Filter of(const EqPoint &point, double rate) {
        const double part = double(point.frequency) / std::max(1.0, rate);
        const bool still = point.hasGain() && std::fabs(point.gain) < 0.005f;
        if (!point.on || still || part >= 0.49) return {};
        const double turn = part * kTau, q = point.q;
        const double height = std::pow(10.0, double(point.gain) / 40.0); // Wurzel der Verstärkung
        Filter f;
        if (!matched(point.kind, turn, q, height, f)) f = warped(point.kind, turn, q, height);
        f.active = true;
        return f;
    }

    /// Übliche Formeln (R. Bristow-Johnson): exakt bei ihrer Frequenz, nahe der höchsten gestaucht.
    static Filter warped(Kind kind, double turn, double q, double height) {
        const double sin = std::sin(turn), cos = std::cos(turn);
        const double alpha = sin / (2 * q), slope = 2 * std::sqrt(height) * alpha;
        const double up = height + 1, down = height - 1;
        double B[3], A[3];
        auto set = [](double *to, double x, double y, double z) { to[0] = x; to[1] = y; to[2] = z; };
        switch (kind) {
        case Kind::peak:
            set(B, 1 + alpha * height, -2 * cos, 1 - alpha * height);
            set(A, 1 + alpha / height, -2 * cos, 1 - alpha / height);
            break;
        case Kind::lowShelf:
            set(B, height * (up - down * cos + slope), 2 * height * (down - up * cos), height * (up - down * cos - slope));
            set(A, up + down * cos + slope, -2 * (down + up * cos), up + down * cos - slope);
            break;
        case Kind::highShelf:
            set(B, height * (up + down * cos + slope), -2 * height * (down + up * cos), height * (up + down * cos - slope));
            set(A, up - down * cos + slope, 2 * (down - up * cos), up - down * cos - slope);
            break;
        case Kind::lowPass:
            set(B, (1 - cos) / 2, 1 - cos, (1 - cos) / 2);
            set(A, 1 + alpha, -2 * cos, 1 - alpha);
            break;
        case Kind::highPass:
            set(B, (1 + cos) / 2, -1 - cos, (1 + cos) / 2);
            set(A, 1 + alpha, -2 * cos, 1 - alpha);
            break;
        case Kind::notch:
            set(B, 1, -2 * cos, 1);
            set(A, 1 + alpha, -2 * cos, 1 - alpha);
            break;
        }
        Filter f;
        for (int i = 0; i < 3; ++i) f.b[i] = B[i] / A[0];
        f.a[0] = A[1] / A[0];
        f.a[1] = A[2] / A[0];
        return f;
    }

    /// Quadrat der Verstärkung des analogen Vorbilds beim `x`-Fachen seiner Frequenz.
    static double analog(Kind kind, double x, double q, double height) {
        auto power = [x](double s0, double s1, double s2) {
            const double r = s0 - s2 * x * x, i = s1 * x;
            return r * r + i * i;
        };
        const double side = std::sqrt(height) / q;
        if (kind == Kind::lowShelf) return height * height * power(height, side, 1) / power(1, side, height);
        if (kind == Kind::highShelf) return height * height * power(1, side, height) / power(height, side, 1);
        return power(1, height / q, 1) / power(1, 1 / (height * q), 1);
    }

    /// Wie das analoge Filter bis zu den höchsten Frequenzen (M. Vicanek, „Matched Second Order Digital Filters“).
    static bool matched(Kind kind, double turn, double q, double height, Filter &out) {
        double pole, damping;
        switch (kind) {
        case Kind::peak: pole = turn; damping = 1 / (2 * height * q); break;
        case Kind::lowShelf: pole = turn / std::sqrt(height); damping = 1 / (2 * q); break;
        case Kind::highShelf: pole = turn * std::sqrt(height); damping = 1 / (2 * q); break;
        default: return false;
        }
        const bool bumpy = kind != Kind::peak && q > 1;
        if (bumpy || pole > 0.95 * kPi) return false;
        const double fall = std::exp(-damping * pole);
        double a1;
        if (damping <= 1) {
            a1 = -2 * fall * std::cos(std::sqrt(1 - damping * damping) * pole);
        } else {
            const double apart = std::sqrt(damping * damping - 1) * pole;
            a1 = -(std::exp(apart - damping * pole) + std::exp(-apart - damping * pole));
        }
        const double a2 = fall * fall;
        auto sq = [](double x) { return x * x; };
        const double squares[3] = {sq(1 + a1 + a2), sq(1 - a1 + a2), -4 * a2};
        const double high = sq(std::sin(turn / 2));
        const double parts[3] = {1 - high, high, 4 * high * (1 - high)};
        const double below = squares[0] * parts[0] + squares[1] * parts[1] + squares[2] * parts[2];
        const double first2 = squares[0] * analog(kind, 0, q, height);
        const double last2 = squares[1] * analog(kind, kPi / turn, q, height);
        const double middle = (below * analog(kind, 1, q, height) - first2 * parts[0] - last2 * parts[1]) / parts[2];
        const double first = std::sqrt(first2), last = std::sqrt(last2);
        const double half = (first + last) / 2;
        const double root = half * half + middle;
        if (root < 0) return false;
        const double b0 = (half + std::sqrt(root)) / 2;
        out.b[0] = b0;
        out.b[1] = (first - last) / 2;
        out.b[2] = -middle / (4 * b0);
        out.a[0] = a1;
        out.a[1] = a2;
        return true;
    }

    /// Verstärkung an einer anderen Stelle, in dB.
    double at(double turn) const {
        if (!active) return 0;
        const double s = std::sin(turn / 2), high = s * s;
        auto power = [high](double c0, double c1, double c2) {
            const double sum = c0 + c1 + c2;
            return sum * sum - 4 * (c0 * c1 + c1 * c2 + 4 * c0 * c2) * high + 16 * c0 * c2 * high * high;
        };
        return 10 * std::log10(std::max(power(b[0], b[1], b[2]) / power(1, a[0], a[1]), 1e-12));
    }
};

/// Benachbarte Bänder addieren sich: Diese Verstärkungen lassen die Summe genau durch die Regler laufen.
inline void bandGains(const float asked[kBands], double rate, float gains[kBands]) {
    bool flat = true;
    for (int i = 0; i < kBands; ++i) { gains[i] = asked[i]; flat = flat && asked[i] == 0; }
    if (flat) return;
    auto turn = [rate](int band) { return kTau * double(kFrequencies[band]) / std::max(1.0, rate); };
    for (int round = 0; round < 40; ++round) {
        Filter filters[kBands];
        for (int i = 0; i < kBands; ++i) filters[i] = Filter::of({true, Kind::peak, kFrequencies[i], gains[i], kBandQ}, rate);
        float wrong = 0;
        for (int band = 0; band < kBands; ++band) {
            if (turn(band) >= 0.98 * kPi) continue;
            double sum = 0;
            for (const Filter &f : filters) sum += f.at(turn(band));
            const float missing = std::clamp(asked[band], -kMostGain, kMostGain) - float(sum);
            gains[band] = std::clamp(gains[band] + missing, -kMostPointGain, kMostPointGain);
            wrong = std::max(wrong, std::fabs(missing));
        }
        if (wrong < 0.01f) break;
    }
}

/// Zehn Regler als Filter
inline std::vector<EqPoint> bandPoints(const float asked[kBands], double rate) {
    float gains[kBands];
    bandGains(asked, rate, gains);
    std::vector<EqPoint> out;
    for (int i = 0; i < kBands; ++i) out.push_back({true, Kind::peak, kFrequencies[i], gains[i], kBandQ});
    return out;
}

/// Höchste Anhebung einer Kurve in dB (0, wenn sie nur absenkt)
inline double highest(const std::vector<Filter> &filters, const std::vector<EqPoint> &points, double rate) {
    const double top = rate * 0.49;
    double most = 0;
    auto at = [&](double hertz) {
        if (hertz >= top) return;
        double sum = 0;
        for (const Filter &f : filters) sum += f.at(kTau * hertz / std::max(1.0, rate));
        most = std::max(most, sum);
    };
    for (int step = 0; step < 160; ++step) at(20.0 * std::pow(1000.0, step / 159.0));
    for (const EqPoint &p : points) at(p.frequency);
    return most;
}

/// Alles, was der Equalizer mit den Samples macht (Verstärkung + Filterreihe).
struct Setup {
    double gain = 1;
    int count = 0;
    Filter filters[kMostPoints];

    bool plain() const {
        if (gain != 1) return false;
        for (int i = 0; i < count; ++i) if (filters[i].active) return false;
        return true;
    }

    bool operator==(const Setup &o) const {
        if (gain != o.gain || count != o.count) return false;
        for (int i = 0; i < count; ++i) {
            const Filter &x = filters[i], &y = o.filters[i];
            if (x.active != y.active) return false;
            if (x.active && (std::memcmp(x.b, y.b, sizeof x.b) || std::memcmp(x.a, y.a, sizeof x.a))) return false;
        }
        return true;
    }
};

constexpr int kChannels = 2;

/// Equalizer mit Überblendung (40 ms) bei jeder Änderung. Ohne Einstellung bleiben die Samples unberührt.
class Equalizer {
public:
    void configure(double rate) { this->rate = rate; quick = 1.0 / (0.04 * std::max(1.0, rate)); reset(); }

    /// Leeren und ohne Überblendung mit `setup` anfangen
    void reset(const Setup &setup = {}) {
        now = {};
        now.setup = setup;
        next = now;
        asked = setup;
        changing = false;
    }

    bool shaping() const { return changing || !now.setup.plain(); }

    void process(float *const *io, int frames, const Setup &wanted) {
        aim(wanted);
        if (!shaping()) return;
        for (int i = 0; i < frames; ++i) {
            if (changing) {
                part += step;
                if (part >= 1) { now = next; changing = false; }
            }
            for (int c = 0; c < kChannels; ++c) {
                const double x = io[c][i];
                double y = now.pass(x, c);
                if (changing) y += (next.pass(x, c) - y) * part;
                io[c][i] = float(y);
            }
        }
        now.settle();
        next.settle();
    }

private:
    struct Chain {
        Setup setup;
        double memory[kMostPoints][kChannels][2] = {};

        double pass(double sample, int c) {
            double v = sample * setup.gain;
            for (int i = 0; i < setup.count; ++i) {
                const Filter &f = setup.filters[i];
                if (!f.active) continue;
                double *m = memory[i][c];
                const double out = f.b[0] * v + m[0];
                m[0] = f.b[1] * v - f.a[0] * out + m[1];
                m[1] = f.b[2] * v - f.a[1] * out;
                v = out;
            }
            return v;
        }
        void settle() {
            for (int i = 0; i < setup.count; ++i)
                for (auto &m : memory[i]) for (double &v : m) if (std::fabs(v) < 1e-30) v = 0;
        }
    };

    void aim(const Setup &wanted) {
        if (wanted == asked) return;
        if (changing) { // immer nur ein Übergang: der laufende endet bald, dann kommt der nächste
            step = std::max(step, (1 - part) * quick);
            return;
        }
        asked = wanted;
        next.setup = wanted;
        std::memset(next.memory, 0, sizeof next.memory);
        for (int i = 0; i < std::min(next.setup.count, now.setup.count); ++i)
            if (next.setup.filters[i].active && now.setup.filters[i].active)
                std::memcpy(next.memory[i], now.memory[i], sizeof next.memory[i]);
        step = quick;
        part = 0;
        changing = true;
    }

    double rate = 48000, quick = 1, part = 0, step = 0;
    Chain now, next;
    Setup asked;
    bool changing = false;
};

/// Hall: acht Verzögerungen, die sich gegenseitig speisen (nach J. Stautner und M. Puckette).
class Reverb {
public:
    bool heard() const { return amount > 0 || tail > silence; }

    void configure(double r) {
        rate = float(r);
        for (int i = 0; i < lines; ++i) {
            line[i].size((delays[i] + drift * 2) * rate);
            length[i] = delays[i] * rate;
            slope[i] = 0;
            phase[i] = float(i) * 0.79f;
            soft[i] = 0;
        }
        before.size(beforeTime * rate);
        for (int i = 0; i < 4; ++i) scatter[i].size(scatterTimes[i] * rate);
        deep = 0; pace = 0; amount = 0; tail = 0;
    }

    void process(float *const *io, int frames, float asked) {
        if (asked <= 0 && !heard()) return;
        const float decay = 1.2f + 3.6f * std::max(asked, amount);
        float gains[lines];
        for (int i = 0; i < lines; ++i) gains[i] = std::pow(10.f, -3 * delays[i] / decay);
        auto pass = [this](float hertz) { return 1 - std::exp(-float(kTau) * hertz / rate); };
        const float soften = pass(5200), deepen = pass(140);
        const float approach = 1 - std::exp(-1 / (0.06f * rate)), forget = std::exp(-1 / (0.2f * rate));
        size_t scatterSteps[4];
        for (int i = 0; i < 4; ++i) scatterSteps[i] = size_t(scatterTimes[i] * rate);
        const size_t beforeSteps = size_t(beforeTime * rate);
        for (int n = 0; n < frames; ++n) {
            const float left = io[0][n], right = io[1][n];
            amount += (asked - amount) * approach;
            if (asked <= 0 && amount < 1e-4f) amount = 0;
            if (pace == 0) {
                for (int i = 0; i < lines; ++i) {
                    const float s = 0.31f + 0.083f * float(i);
                    phase[i] = std::fmod(phase[i] + float(kTau) * s * paceSteps / rate, float(kTau));
                    const float goal = (delays[i] + drift * std::sin(phase[i])) * rate;
                    slope[i] = (goal - length[i]) / paceSteps;
                }
            }
            pace = (pace + 1) % paceSteps;
            const float middle = (left + right) * 0.5f * std::sqrt(std::min(amount, 1.f));
            deep += (middle - deep) * deepen;
            before.push(middle - deep);
            float inside = before.ago(beforeSteps);
            for (int i = 0; i < 4; ++i) {
                const float held = scatter[i].ago(scatterSteps[i] > 0 ? scatterSteps[i] - 1 : 0);
                const float fresh = inside - held * 0.62f;
                scatter[i].push(fresh);
                inside = held + fresh * 0.62f;
            }
            float echoes[lines], spread[lines];
            for (int i = 0; i < lines; ++i) {
                length[i] += slope[i];
                const float echo = line[i].between(length[i] - 1) * gains[i];
                soft[i] += (echo - soft[i]) * soften;
                echoes[i] = spread[i] = soft[i];
            }
            for (int half = 4; half; half >>= 1)
                for (int i = 0; i < lines; ++i)
                    if (!(i & half)) {
                        const float a = spread[i], b = spread[i + half];
                        spread[i] = a + b;
                        spread[i + half] = a - b;
                    }
            for (int i = 0; i < lines; ++i) {
                const float side = i % 2 == 0 ? inside : -inside;
                line[i].push(spread[i] * 0.70710678f * 0.5f + side * 0.35f + 1e-18f);
            }
            const float wideL = echoes[0] - echoes[2] + echoes[4] - echoes[6];
            const float wideR = echoes[1] - echoes[3] + echoes[5] - echoes[7];
            tail = std::max({std::fabs(wideL), std::fabs(wideR), tail * forget});
            const float near = 1 - 0.28f * amount;
            io[0][n] = left * near + wideL;
            io[1][n] = right * near + wideR;
        }
        if (!heard()) configure(rate);
    }

private:
    static constexpr int lines = 8, paceSteps = 32;
    static constexpr float delays[lines] = {0.0371f, 0.0413f, 0.0467f, 0.0539f, 0.0593f, 0.0679f, 0.0743f, 0.0831f};
    static constexpr float scatterTimes[4] = {0.0047f, 0.0036f, 0.0127f, 0.0093f};
    static constexpr float beforeTime = 0.018f, drift = 0.00025f, silence = 1e-5f;

    struct Line {
        std::vector<float> samples;
        size_t at = 0;
        void size(float frames) { samples.assign(size_t(std::ceil(frames)) + 4, 0.f); at = 0; }
        void push(float x) { at = at + 1 == samples.size() ? 0 : at + 1; samples[at] = x; }
        float ago(size_t steps) const {
            const size_t n = samples.size();
            size_t i = at + n - std::min(steps, n - 1);
            return samples[i >= n ? i - n : i];
        }
        float between(float steps) const {
            const size_t whole = size_t(steps);
            const float a = ago(whole), b = ago(whole + 1);
            return a + (b - a) * (steps - float(whole));
        }
    };

    float rate = 48000;
    Line line[lines], before, scatter[4];
    float soft[lines] = {}, length[lines] = {}, slope[lines] = {}, phase[lines] = {};
    float deep = 0, amount = 0, tail = 0;
    int pace = 0;
};

/// Begrenzer (−0,2 dB) mit 5 ms Vorausschau; tritt zur Seite, wenn nichts zu tun ist – dann sind die Samples exakt.
class Limiter {
public:
    void configure(double r) {
        rate = r;
        auto frames = [r](double s) { return size_t(std::max(1.0, std::ceil(s * r))); };
        ahead = frames(0.005);
        window = ahead + frames(0.030) + 4;
        back = 1 - std::exp(-1 / (0.160 * std::max(1.0, r)));
        change = float(1 / (0.010 * std::max(1.0, r)));
        capacity = 1;
        while (capacity < window + 2) capacity <<= 1;
        leastGain.assign(capacity, 1);
        leastTime.assign(capacity, 0);
        for (auto &l : line) l.assign(ahead, 0.f);
        gains.assign(ahead, 1);
        reset();
    }

    void reset() {
        for (auto &l : line) std::fill(l.begin(), l.end(), 0.f);
        std::fill(gains.begin(), gains.end(), 1.0);
        sum = double(ahead); at = 0; head = tail = 0; clock = 0; gain = 1; since = 0; part = 0;
        std::memset(last, 0, sizeof last);
    }

    bool active() const { return part > 0 || since > 0; }
    /// Vorausschau = Verzögerung in Frames
    size_t lookahead() const { return ahead; }
    static constexpr float highestPeak() { return ceiling; }

    void process(float *const *io, int frames, bool wanted) {
        if (!wanted && !active()) return;
        for (int n = 0; n < frames; ++n) {
            float peak = 0;
            for (int c = 0; c < kChannels; ++c) {
                const float x = io[c][n];
                float *l = last[c];
                const float between = (9 * (l[1] + l[2]) - l[0] - x) / 16;
                peak = std::max({peak, std::fabs(x), std::fabs(between)});
                l[0] = l[1]; l[1] = l[2]; l[2] = x;
            }
            const float g = float(advance(peak));
            ++since;
            if (since > ahead) part += std::clamp((wanted ? 1.f : 0.f) - part, -change, change);
            for (int c = 0; c < kChannels; ++c) {
                const float x = io[c][n];
                const float late = line[c][at] * g;
                line[c][at] = x;
                io[c][n] = part >= 1 ? late : x + (late - x) * part;
            }
            at = at + 1 == ahead ? 0 : at + 1;
        }
        if (!wanted && part == 0) reset();
    }

private:
    double advance(float peak) {
        const double asked = peak > ceiling ? double(ceiling / peak) : 1;
        const size_t mask = capacity - 1;
        while (head != tail && leastGain[(tail - 1) & mask] >= asked) --tail;
        leastGain[tail & mask] = asked;
        leastTime[tail & mask] = clock;
        ++tail;
        while (leastTime[head & mask] + window <= clock) ++head;
        ++clock;
        const double least = leastGain[head & mask];
        if (least < gain) gain = least;
        else {
            const double next = gain + (least - gain) * back;
            gain = least - next < 1e-6 ? least : next;
        }
        sum += gain - gains[at];
        gains[at] = gain;
        return std::min(sum / double(ahead), 1.0);
    }

    static constexpr float ceiling = 0.977f;
    double rate = 48000, back = 0, gain = 1, sum = 1;
    float change = 0, part = 0;
    size_t ahead = 1, window = 1, capacity = 1, at = 0, since = 0;
    uint64_t head = 0, tail = 0, clock = 0;
    std::vector<float> line[kChannels];
    std::vector<double> gains, leastGain;
    std::vector<uint64_t> leastTime;
    float last[kChannels][3] = {};
};

/// Lautheit eines ganzen Titels nach ITU-R BS.1770-4 (LUFS) und höchster Sample-Wert.
class LoudnessMeter {
public:
    LoudnessMeter(double rate, int channels) : channels(std::clamp(channels, 1, kChannels)), step(size_t(rate / 10)) {
        // K-Bewertung für jede Abtastrate (analoge Vorbilder, bilinear umgesetzt)
        auto shelf = [rate] {
            const double f0 = 1681.974450955533, G = 3.999843853973347, Q = 0.7071752369554196;
            const double K = std::tan(kPi * f0 / rate), Vh = std::pow(10, G / 20), Vb = std::pow(Vh, 0.4996667741545416);
            const double a0 = 1 + K / Q + K * K;
            Filter f;
            f.b[0] = (Vh + Vb * K / Q + K * K) / a0; f.b[1] = 2 * (K * K - Vh) / a0; f.b[2] = (Vh - Vb * K / Q + K * K) / a0;
            f.a[0] = 2 * (K * K - 1) / a0; f.a[1] = (1 - K / Q + K * K) / a0;
            return f;
        };
        auto pass = [rate] {
            const double f0 = 38.13547087602444, Q = 0.5003270373238773;
            const double K = std::tan(kPi * f0 / rate), a0 = 1 + K / Q + K * K;
            Filter f;
            f.b[0] = 1; f.b[1] = -2; f.b[2] = 1;
            f.a[0] = 2 * (K * K - 1) / a0; f.a[1] = (1 - K / Q + K * K) / a0;
            return f;
        };
        filters[0] = shelf();
        filters[1] = pass();
    }

    void push(const float *const *samples, size_t frames) {
        for (size_t i = 0; i < frames; ++i) {
            for (int c = 0; c < channels; ++c) {
                double v = samples[c][i];
                top = std::max(top, std::fabs(samples[c][i]));
                for (int f = 0; f < 2; ++f) {
                    double *m = memory[c][f];
                    const Filter &k = filters[f];
                    const double out = k.b[0] * v + m[0];
                    m[0] = k.b[1] * v - k.a[0] * out + m[1];
                    m[1] = k.b[2] * v - k.a[1] * out;
                    v = out;
                }
                sum += v * v;
            }
            if (++count == step) {
                parts.push_back(sum / double(step));
                sum = 0;
                count = 0;
            }
        }
    }

    /// −∞ (−200) bei Stille
    double lufs() const {
        std::vector<double> blocks; // 400 ms, alle 100 ms
        for (size_t i = 3; i < parts.size(); ++i) blocks.push_back((parts[i] + parts[i - 1] + parts[i - 2] + parts[i - 3]) / 4);
        auto level = [this](double power) { return -0.691 + 10 * std::log10(std::max(power * (channels == 1 ? 2 : 1), 1e-20)); };
        auto mean = [&](double gate) {
            double s = 0; size_t n = 0;
            for (double b : blocks) if (level(b) > gate) { s += b; ++n; }
            return n ? s / double(n) : 0;
        };
        const double rough = mean(-70);
        if (rough <= 0) return -200;
        return level(mean(std::max(-70.0, level(rough) - 10)));
    }
    float peak() const { return top; }

private:
    int channels;
    size_t step, count = 0;
    double sum = 0;
    float top = 0;
    Filter filters[2];
    double memory[kChannels][2][2] = {};
    std::vector<double> parts;
};

} // namespace ht
