import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Namespace private var playerNS

    var body: some View {
        Group {
            if app.showsLogin {
                LoginView()
            } else {
                tabs
            }
        }
        // „Musik hinzufügen“: Ordner oder Dateien werden referenziert (Bookmark), nicht kopiert
        .onChange(of: app.importRequest) { _, kind in
            guard let kind else { return }
            app.importRequest = nil
            DocumentPicker.shared.present(kind) { urls in app.importLocal(.success(urls)) }
        }
        // „Öffnen in HomeTune“ / „Teilen“ aus der Dateien-App
        .onOpenURL { url in app.receive([url]) }
    }

    private var tabs: some View {
        @Bindable var app = app
        return TabView(selection: $app.tab) {
            Tab("Startseite", systemImage: "house.fill", value: AppTab.home) {
                NavigationStack(path: $app.homePath) { HomeView().withRoutes() }
            }
            Tab("Mediathek", systemImage: "square.stack.fill", value: AppTab.library) {
                NavigationStack(path: $app.libraryPath) { LibraryView().withRoutes() }
            }
            Tab("Suchen", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                NavigationStack(path: $app.searchPath) { SearchView().withRoutes() }
            }
        }
        .tabViewBottomAccessory {
            MiniPlayer(namespace: playerNS)
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .fullScreenCover(isPresented: $app.showNowPlaying) {
            NowPlayingView()
                .navigationTransition(.zoom(sourceID: "miniArtwork", in: playerNS))
        }
        // Über dem Vollbild-Player zeigt NowPlayingView diese Blätter selbst
        .modifier(SongSheets(active: !app.showNowPlaying))
        .sheet(isPresented: $app.showSettings) {
            SettingsView()
        }
        .overlay(alignment: .top) { NoticeOverlay() }
        // Dateien im HomeTune-Ordner gehören der App: fragen, ob auch die Datei gelöscht werden soll (Standard: nein)
        .confirmationDialog("Aus der Mediathek entfernen?", isPresented: Binding(get: { app.pendingLocalRemoval != nil },
                                                                                 set: { if !$0 { app.pendingLocalRemoval = nil } }),
                            titleVisibility: .visible) {
            Button("Nur aus der Mediathek entfernen") { app.confirmLocalRemoval(deleteFiles: false) }
            Button("Auch Datei löschen", role: .destructive) { app.confirmLocalRemoval(deleteFiles: true) }
            Button("Abbrechen", role: .cancel) { app.pendingLocalRemoval = nil }
        } message: {
            Text("Die Datei liegt im HomeTune-Ordner. Soll sie auch dort gelöscht werden?")
        }
    }
}

/// Blätter zu einem Titel: „Zur Playlist hinzufügen“, „Klang dieses Titels“
struct SongSheets: ViewModifier {
    @Environment(AppModel.self) private var app
    let active: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { active && app.addToPlaylist != nil }, set: { if !$0 && active { app.addToPlaylist = nil } })) {
                AddToPlaylistSheet(songs: app.addToPlaylist ?? [])
            }
            .sheet(item: Binding(get: { active ? app.songSound : nil }, set: { if active { app.songSound = $0 } })) { song in
                NavigationStack {
                    SongSoundView(player: app.player, song: song)
                        .navigationTitle(song.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { app.songSound = nil } } }
                }
                .tint(.accent)
            }
    }
}

extension View {
    /// Detailseiten für alle Navigationsstapel.
    func withRoutes() -> some View {
        navigationDestination(for: Route.self) { route in
            switch route {
            case .album(let id): AlbumDetailView(albumID: id)
            case .artist(let id): ArtistDetailView(artistID: id)
            case .playlist(let id): PlaylistDetailView(playlistID: id)
            case .genre(let g): GenreDetailView(genre: g)
            case .composer(let c): ComposerDetailView(name: c)
            case .section(let s): s.destination
            case .localAlbums: AlbumsView(localOnly: true)
            case .localArtists: ArtistsView(localOnly: true)
            case .localSongs: SongsView(localOnly: true)
            case .stats: StatsView()
            }
        }
    }
}

extension LibrarySection {
    @ViewBuilder var destination: some View {
        switch self {
        case .playlists: PlaylistsView()
        case .artists: ArtistsView()
        case .albums: AlbumsView()
        case .songs: SongsView()
        case .genres: GenresView()
        case .composers: ComposersView()
        case .favorites: FavoriteSongsView()
        case .downloaded: DownloadedView()
        case .onThisIPhone: LocalMusicView()
        }
    }
}

/// Einblendung oben (Apple: MusicNotice).
struct NoticeOverlay: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let n = app.notice.current {
            Label(n.text, systemImage: n.icon)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18).padding(.vertical, 11)
                .glassEffect(.regular, in: .capsule)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .id(n.id)
                .accessibilityIdentifier("notice")
                .animation(.spring(duration: 0.35), value: n.id)
        }
    }
}
