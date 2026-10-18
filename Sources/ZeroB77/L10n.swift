import Foundation

/// All user-visible strings, English + Polish. `pl == true` → Polish.
/// Kept in code (not .strings files) so the SwiftPM build needs no Xcode catalog.
/// Casing rule: lowercase first letter unless it's a complete sentence
/// (imperatives like "Odśwież urządzenia" count as sentences).
struct T {
    let pl: Bool
    init(pl: Bool) { self.pl = pl }

    // App chrome
    var appName: String { "0B77" }
    var appSubtitle: String { pl ? "Mostek AC-3" : "AC-3 bridge" }
    var languageLabel: String { pl ? "Język" : "Language" }
    var languageSystem: String { pl ? "Systemowy" : "System" }

    // Device pickers
    var inputLabel: String { pl ? "Wejście (6 kan.)" : "Input (6ch)" }
    var outputLabel: String { pl ? "Wyjście" : "Output" }
    func channelsIn(_ n: Int) -> String { pl ? "\(n) wej." : "\(n) in" }
    func channelsOut(_ n: Int) -> String { pl ? "\(n) wyj." : "\(n) out" }

    // Settings
    var firstChannelLabel: String { pl ? "Kanały wyjścia" : "Output channels" }
    func channelPair(_ ch: Int) -> String { "\(ch)–\(ch + 1)" }
    /// 6-channel bank starting at ch (hard 5.1): 1–6, 2–7, …
    func channelSet(_ ch: Int) -> String { "\(ch)–\(ch + 5)" }
    var inputChannelsLabel: String { pl ? "Kanały wejścia" : "Input channels" }
    var bitrateLabel: String { pl ? "Przepływność AC-3" : "AC-3 bitrate" }
    func bitrateUnit(_ b: Int) -> String { pl ? "\(b) kb/s" : "\(b) kbps" }
    var bufferLabel: String { pl ? "Bufor" : "Buffer" }
    func bufferRow(_ n: Int) -> String { "\(n) (~\(n * 32) ms)" }

    // Buttons
    var start: String { "Start" }
    var stop: String { "Stop" }
    var confirmSpeakers: String { pl ? "Potwierdź: start na 1–2" : "Confirm: start on 1–2" }
    var quit: String { pl ? "Zakończ" : "Quit" }
    var about: String { pl ? "Informacje" : "About" }
    var back: String { pl ? "Wróć" : "Back" }
    var checkUpdates: String { pl ? "Sprawdź aktualizacje" : "Check for Updates" }
    var upToDate: String { pl ? "Aktualna" : "Up to Date" }
    func version(_ v: String) -> String { pl ? "Wersja \(v)" : "Version \(v)" }
    func built(_ d: String) -> String { pl ? "Zbudowano \(d)" : "Built \(d)" }
    var madeBy: String { pl ? "Przygotował Mary, z pomocą Meta Spark 1.3" : "Made by Mary, with help of Meta Spark 1.3" }
    var repoLabel: String { "github.com/Maryushi3/0b77-ac3-bridge" }
    var repoURL: String { "https://github.com/Maryushi3/0b77-ac3-bridge" }

    // Status
    var stopped: String { pl ? "Zatrzymano" : "Stopped" }
    var streaming: String { pl ? "transmisja" : "streaming" }
    var buffering: String { pl ? "buforowanie" : "buffering" }
    func running(_ mode: String, fill: Int, max: Int, drops: Int, underruns: Int, peak: String) -> String {
        pl ? "Działa (\(mode))\nbufor \(fill)/\(max) ramek\nodrzucone \(drops) | underruny \(underruns)\n\(peak)"
            : "Running (\(mode))\nbuffer \(fill)/\(max) frames\ndropped \(drops) | underruns \(underruns)\n\(peak)"
    }
    var inputSilent: String { pl ? "wej. cisza" : "in silent" }
    func inputPeak(_ db: Int) -> String { pl ? "szczyt wej. \(db) dBFS" : "in peak \(db) dBFS" }
    func runSummary(inName: String, inCh: Int, outName: String, ch: Int) -> String {
        "\(inName) \(inCh)–\(inCh + 5) → \(outName) \(ch)–\(ch + 1)"
    }

    // Updates (check only — installs stay manual, see MAINTAINING)
    func updateAvailable(_ v: String) -> String {
        pl ? "dostępna aktualizacja: \(v)" : "update available: \(v)"
    }
    var download: String { pl ? "pobierz" : "download" }

    // Preflight
    var ffmpegMissing: String { pl ? "Nie znaleziono ffmpeg — odpal: brew install ffmpeg"
        : "ffmpeg not found — run: brew install ffmpeg" }
    func inputRate(_ hz: Double) -> String {
        pl ? String(format: "wejście: %.0f Hz — ustaw 48 kHz w Konfiguratorze MIDI Audio", hz)
            : String(format: "input at %.0f Hz — set 48 kHz in Audio MIDI Setup", hz)
    }
    func outputRate(_ hz: Double) -> String {
        pl ? String(format: "wyjście: %.0f Hz — ustaw 48 kHz w Konfiguratorze MIDI Audio", hz)
            : String(format: "output at %.0f Hz — set 48 kHz in Audio MIDI Setup", hz)
    }

    // Errors
    var micDenied: String {
        pl ? "Brak zgody na mikrofon — włącz 0B77 w: Ustawienia systemowe > Prywatność i bezpieczeństwo > Mikrofon. (macOS wymaga jej do przechwytywania dźwięku, także z BlackHole.)"
            : "Microphone permission denied — enable 0B77 in System Settings > Privacy & Security > Microphone. (macOS requires it for any audio capture, including BlackHole.)"
    }
    var pickDevices: String { pl ? "Wybierz urządzenia wejściowe i wyjściowe." : "Pick input and output devices." }
    var sameDevice: String { pl ? "Wejście i wyjście nie mogą być tym samym urządzeniem."
        : "Input and output can't be the same device." }
    var deviceGone: String { pl ? "Wybrane urządzenie zniknęło. Wybierz je ponownie w menu."
        : "Selected device disappeared. Pick it again in the menu." }
    func onlyChannels(_ n: Int) -> String {
        pl ? "Urządzenie wyjściowe ma tylko \(n) kanałów."
            : "Output device only has \(n) channels."
    }
    func onlyInputChannels(_ n: Int) -> String {
        pl ? "Urządzenie wejściowe ma tylko \(n) kanałów."
            : "Input device only has \(n) channels."
    }
    var speakerConfirm: String {
        pl ? "Kanały 1–2 to głośniki — zakodowany AC-3 to hałas o pełnej skali. Naciśnij Start ponownie, aby potwierdzić."
            : "Channels 1–2 feed your speakers — encoded AC-3 there is full-scale noise. Press Start again to confirm."
    }
    func couldNotStart(_ e: String) -> String { pl ? "Nie można uruchomić:\n\(e)" : "Could not start:\n\(e)" }
    var encoderStopped: String { pl ? "koder zakończył działanie" : "encoder stopped" }
    var stoppedDeviceChanged: String {
        pl ? "Zatrzymano: zmieniono urządzenie audio (przepięcie lub zmiana częstotliwości)"
            : "Stopped: audio device changed (replug or sample-rate flip)"
    }
    // Focusrite mixer guard (casing: fragments lowercase, names keep theirs)
    func focusriteBlocked(_ n: Int) -> String {
        pl ? "Kontrola miksera Focusrite nie przeszła. S/PDIF musi nieść tylko Playback \(n)–\(n + 1):"
            : "Focusrite mixer check failed. S/PDIF must carry Playback \(n)–\(n + 1) and nothing else:"
    }
    func focusriteStopped(_ n: Int) -> String {
        pl ? "Mikser Focusrite zmienił się podczas transmisji, więc strumień AC-3 zatrzymano. S/PDIF musi nieść tylko Playback \(n)–\(n + 1):"
            : "The Focusrite mixer changed while streaming, so the AC-3 stream was stopped. S/PDIF must carry Playback \(n)–\(n + 1) and nothing else:"
    }
    var stoppedFocusrite: String { pl ? "Zatrzymano: zmienił się mikser Focusrite" : "Stopped: Focusrite mixer changed" }
    func focusriteOK(_ n: Int) -> String {
        pl ? "Focusrite: S/PDIF niesie tylko Playback \(n)–\(n + 1)" : "Focusrite: S/PDIF carries only Playback \(n)–\(n + 1)"
    }
    func focusriteLine(_ issue: String) -> String { "Focusrite: \(issue)" }
    func focusriteList(_ header: String, _ issues: [FocusriteIssue], pair n: Int) -> String {
        ([header] + issues.map { "• " + focusriteIssue($0, pair: n) }).joined(separator: "\n")
    }
    func focusriteIssue(_ i: FocusriteIssue, pair n: Int) -> String {
        let p = "Playback \(n)–\(n + 1)"
        switch i {
        case .serverUnavailable:
            return pl ? "Focusrite Control nie działa (0B77 czyta przez niego mikser)"
                : "Focusrite Control isn't running (0B77 reads the mixer through it)"
        case .deviceUnknown:
            return pl ? "Focusrite Control nie widzi tego interfejsu" : "Focusrite Control doesn't list this interface"
        case .waiting:
            return pl ? "wczytuję stan miksera z Focusrite Control" : "still loading the mixer state from Focusrite Control"
        case .spdifOff(let m):
            return pl ? "S/PDIF wyłączony (tryb cyfrowy: \(m))" : "S/PDIF is off (digital mode: \(m))"
        case .clockUnlocked:
            return pl ? "zegar interfejsu nie jest zablokowany" : "the interface clock isn't locked"
        case .sampleRate(let r):
            return pl ? "interfejs pracuje z \(r), potrzeba 48 kHz" : "the interface runs at \(r), needs 48 kHz"
        case .spdifMuted:
            return pl ? "wyjście S/PDIF jest wyciszone" : "the S/PDIF output is muted"
        case .spdifTalkback:
            return pl ? "talkback jest przypisany do wyjścia S/PDIF" : "talkback is assigned to the S/PDIF output"
        case .spdifSource(let src):
            return pl ? "S/PDIF dostaje \(src), potrzeba \(p) (bezpośrednio albo przez jeden miks stereo)"
                : "S/PDIF is fed by \(src), needs \(p) (directly or through one stereo mix)"
        case .mixNotStereo(let m):
            return pl ? "\(m) nie jest miksem stereo" : "\(m) isn't a stereo mix"
        case .mixTalkback(let m):
            return pl ? "talkback trafia do \(m)" : "talkback goes into \(m)"
        case .mixExtra(let m, let src):
            return pl ? "\(m): \(src) nie jest wyciszony" : "\(m): \(src) is unmuted"
        case .pairMissing(let m):
            return pl ? "\(m): \(p) wyciszony, brak go w miksie lub wyłączony przez solo"
                : "\(m): \(p) is muted, missing or silenced by a solo"
        case .pairMono(let m):
            return pl ? "\(m): \(p) musi być jednym wejściem stereo" : "\(m): \(p) must sit in one stereo input"
        case .pairTwice(let m):
            return pl ? "\(m): \(p) jest w miksie dwa razy" : "\(m): \(p) is in the mix twice"
        case .pairGain(let m, let g):
            return pl ? "\(m): \(p) na \(g) dB, potrzeba 0 dB" : "\(m): \(p) at \(g) dB, needs 0 dB"
        case .pairPan(let m, let pan):
            return pl ? "\(m): \(p) przesunięty (\(pan)), potrzeba środka" : "\(m): \(p) panned (\(pan)), needs centre"
        }
    }

    var deviceChangedHelp: String {
        pl ? "Urządzenie audio uległo zmianie — mostek zatrzymany dla ochrony wyjść. Sprawdź urządzenia i kanały, potem wystartuj ponownie."
            : "Audio device changed — bridge stopped to protect the outputs. Verify devices and channels, then Start again."
    }
}
