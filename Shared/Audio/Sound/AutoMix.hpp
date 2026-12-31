// AutoMix: Übergang von einem Titel zum nächsten, wie ihn ein DJ machen würde.
//
// C++-Portierung aus „apple-music-rust“ 0.2.4 (MIT/Apache-2.0, https://github.com/cheditx/apple-music-rust,
// crates/am-automix und crates/am-analysis/src/shape.rs), siehe Vendor/apple-music-rust.
//
//  * `Small`/`shape`: wie ein Titel gebaut ist (Anfang, Ende, Takt, Takte mit Bass/Stimme/Höhen, neue Teile)
//  * `plan`: welcher Übergang zu zwei Titeln passt und wo in ihnen; ohne klaren Takt ein sanftes Überblenden
//  * `render`: rechnet den Übergang fertig aus (vorab, nicht im Audio-Thread)
//
// Zeiten in Sekunden ab dem Beginn des jeweiligen Titels.
#pragma once

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

namespace ht::mix {

// MARK: Aufbau eines Titels

struct Pulse {
    double beat = 0.5; ///< Sekunden je Schlag
    double bar = 0;    ///< Beginn eines Taktes
    float trust = 0;   ///< wie sicher die Musik ihm folgt (0…1)
};

struct Bar {
    float bass = 0, middle = 0, high = 0; ///< dB gegenüber dem Üblichen im Titel
    float beat = 0, turn = 0, seam = 0, drop = 0;
    std::array<float, 12> notes{};
};

struct Grid {
    Pulse pulse;
    std::vector<Bar> bars;
    double bar() const { return pulse.beat * 4; }
    double at(double index) const { return pulse.bar + index * bar(); }
    double when(double time) const { return (time - pulse.bar) / bar(); }
};

struct Shape {
    double length = 0, start = 0, end = 0;
    double full_until = 0; ///< hier zuletzt in üblicher Lautstärke
    std::shared_ptr<const Grid> head, tail;
    std::vector<float> levels; ///< dB alle 0,1 s
    float usual() const;
};

/// Titel verkleinert (mono, ~22 kHz), während er gelesen wird
class Small {
public:
    Small(double rate, int channels);
    /// Kanäle getrennt (planar)
    void push(const float *const *channels, size_t frames);
    double seconds() const { return double(samples.size()) / rate; }

    std::vector<float> samples;
    double rate;

private:
    size_t every;
    int channels;
    float sum = 0;
    size_t count = 0;
};

Shape shape(const Small &song);

// MARK: Übergang planen

enum class Style : int { swap = 0, build, loop, fade, joined };
enum class Length : int { brief = 0, medium, extended };

/// Wo ein Titel während des Übergangs ist (Tempo gleitet von `speed` zu `ends`)
struct Path {
    double enters = 0, speed = 1, holds = 0, settles = 0, ends = 1;
    double at(double time) const;
    double when(double point) const;
    double pace(double time) const;
    double settled() const { return speed == 1 ? 0 : holds + settles; }
};

/// Ein Regler: Stellen (Sekunden, Wert), dazwischen gerade Linien
class Lane {
public:
    static Lane still(float value);
    Lane to(double time, float value) const;
    Lane jump(double time, float value) const;
    Lane ease(double from, double to, float value) const;
    Lane after(double time) const;
    Lane then(const Lane &rest) const;
    float at(double time) const;
    bool stays(float value) const;
    std::vector<std::pair<double, float>> places;
};

struct Knobs {
    Lane volume = Lane::still(1), bass = Lane::still(0), filter = Lane::still(0), reverb = Lane::still(0), echo = Lane::still(0);
};

/// Bei `at` geht es ab `from` weiter
struct Cut { double at = 0, from = 0; };

struct Mix {
    Style style = Style::fade;
    int bars = 0;
    double leaves = 0;  ///< hier beginnt der laufende Titel zu weichen
    double length = 0;  ///< so lange sind beide zu hören
    double swap = 0;    ///< danach gilt der nächste als der laufende
    Path leaving, path;
    std::optional<std::pair<double, double>> tempo;
};

struct Score {
    Knobs knobs[2];
    std::vector<Cut> cuts[2];
    double shift = 0, echo = 0;
    float louder = 0;

    /// Sekunden, bis der nächste Titel allein und unverändert läuft
    double lasts(const Mix &mix) const;
    /// Gebrauchte Ausschnitte beider Titel (von, bis)
    std::array<std::pair<double, double>, 2> parts(const Mix &mix) const;
};

using Words = std::vector<std::pair<double, double>>;

struct Request {
    const Shape *current = nullptr, *next = nullptr;
    const Words *current_words = nullptr, *next_words = nullptr;
    double earliest = 0;
    bool untouched = false;
    Length length = Length::medium;
    std::optional<Style> last;
};

std::optional<std::pair<Mix, Score>> plan(const Request &request);

// MARK: Übergang rechnen

/// Ausschnitt eines Titels: Kanäle verschränkt, beginnt bei Frame `from` des Titels
struct Piece {
    const float *samples = nullptr;
    size_t frames = 0;
    int64_t from = 0;
};

struct Rendered {
    std::vector<float> samples; ///< verschränkt
    int64_t next = 0;           ///< Frame des nächsten Titels, mit dem es weitergeht
};

Rendered render(const Piece &current, const Piece &next, int channels, uint32_t rate, const Mix &mix, const Score &score);

} // namespace ht::mix
