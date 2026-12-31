import XCTest

/// Klang-Einstellungen auf dem iPhone: Equalizer, Filter, Tempo, Übergänge, Titel-Blatt, Warteliste sichern (Demo-Konto).
final class SoundFlowTests: XCTestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HOMETUNE_SERVER"], let user = env["HOMETUNE_DEMO_USER"], let pw = env["HOMETUNE_DEMO_PASSWORD"] else {
            throw XCTSkip("Kein Testserver in der Umgebung")
        }
        app = XCUIApplication()
        app.launchEnvironment = ["HOMETUNE_SERVER": server, "HOMETUNE_USER": user, "HOMETUNE_PASSWORD": pw]
        app.launchArguments += ["-tuning", "440", "-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        app.launch()
    }

    private func shot(_ name: String) {
        let s = XCUIScreen.main.screenshot()
        let a = XCTAttachment(screenshot: s); a.name = name; a.lifetime = .keepAlways; add(a)
        if let dir = ProcessInfo.processInfo.environment["SHOT_DIR"] {
            try? s.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    private func reveal(_ e: XCUIElement) {
        for _ in 0..<12 where !(e.exists && e.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(e.exists && e.isHittable, "\(e)")
    }

    private func flip(_ id: String) {
        let row = app.switches[id].firstMatch
        reveal(row)
        let inner = row.switches.firstMatch
        (inner.exists ? inner : row).tap()
    }

    func testSoundInPlayer() throws {
        app.tabBars.buttons["Mediathek"].tap()
        let albums = app.buttons["section.albums"].firstMatch
        XCTAssertTrue(albums.waitForExistence(timeout: 15))
        albums.tap()
        let album = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Harbor Lights")).firstMatch
        XCTAssertTrue(album.waitForExistence(timeout: 15))
        album.tap()
        let play = app.buttons["play.button"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        play.tap()
        let mini = app.descendants(matching: .any)["miniPlayer"].firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 15))
        mini.tap()
        let more = app.buttons["Mehr"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        let song = app.buttons["Klang dieses Titels …"].firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 5))
        shot("sound-menu")
        song.tap()
        XCTAssertTrue(app.descendants(matching: .any)["songSound.eq"].firstMatch.waitForExistence(timeout: 5))
        flip("songSound.effect")
        sleep(1)
        shot("sound-song")
        flip("songSound.effect")
        app.buttons["Fertig"].firstMatch.tap()

        let queue = app.buttons["nowPlaying.queue"].firstMatch
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        queue.tap()
        XCTAssertTrue(app.buttons["queue.autoplay"].firstMatch.waitForExistence(timeout: 5))
        sleep(1)
        shot("sound-queue")
        app.buttons["queue.save"].firstMatch.tap()
        sleep(2)
        shot("sound-save")
        app.buttons["Abbrechen"].firstMatch.tap()
        queue.tap()

        more.tap()
        app.buttons["nowPlaying.sound"].firstMatch.tap()
        sleep(2)
        shot("sound-player")
        XCTAssertTrue(app.switches["sound.eq"].firstMatch.waitForExistence(timeout: 5))
        app.swipeUp()
        app.swipeDown()
        flip("sound.eq")
        sleep(1)
        shot("sound-eq")
        app.buttons["Filter"].firstMatch.tap()
        sleep(1)
        let add = app.buttons["sound.addPoint"].firstMatch
        reveal(add)
        add.tap()
        sleep(1)
        shot("sound-points")
        reveal(app.buttons["AutoMix"].firstMatch)
        app.buttons["AutoMix"].firstMatch.tap()
        sleep(1)
        shot("sound-mix")
        // Alles wieder auf Original, damit die anderen Tests unverändert laufen
        reveal(app.buttons["sound.reset"].firstMatch)
        app.buttons["sound.reset"].firstMatch.tap()
        sleep(1)
        shot("sound-reset")
    }
}
