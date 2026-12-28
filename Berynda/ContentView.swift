import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var networkMonitor: NetworkMonitor
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appearance.mode") private var appearanceMode = "system"

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                TabletRootView()
            } else {
                PhoneRootView()
            }
        }
        .background(BeryndaColor.paper.ignoresSafeArea())
        .preferredColorScheme(preferredColorScheme)
        .safeAreaInset(edge: .top, spacing: 0) {
            if networkMonitor.status == .offline {
                Label("Немає з’єднання з мережею", systemImage: "wifi.slash")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .background(BeryndaColor.deepAccent)
                    .accessibilityIdentifier("network.offline-banner")
                }
        }
        // The banner appears without moving focus, so VoiceOver says it.
        .onChange(of: networkMonitor.status) { _, status in
            if status == .offline { VoiceOver.announce(L("Немає з’єднання з мережею")) }
        }
        .fullScreenCover(item: $environment.presentedReader) { presentation in
            ReaderView(
                fileID: presentation.fileID,
                fallbackTitle: presentation.fallbackTitle,
                initialPage: presentation.initialPage,
                initialCharOffset: presentation.initialCharOffset,
                initialLocator: presentation.initialLocator,
                repository: environment.readerRepository,
                session: environment.session,
                account: environment.account,
                localPositions: environment.localReadingPositions,
                library: environment.library
            )
        }
        .task { environment.consumePendingRoute() }
        .onChange(of: environment.pendingRoute) { _, _ in
            environment.consumePendingRoute()
        }
        .task { await environment.account.restore() }
        // Back in the foreground: send what was queued, look after the
        // offline shelf.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await environment.syncNow() } }
        }
        .sheet(isPresented: showsRootAuthentication, onDismiss: {
            environment.authenticationDismissed()
        }) {
            AuthenticationView(
                account: environment.account,
                onAuthenticated: { await environment.resumePendingAuthenticatedAction() }
            )
        }
        .sheet(item: $environment.presentedAuthenticationLink) { presentation in
            AuthenticationLinkView(
                route: presentation.route,
                account: environment.account
            )
        }
        .alert("Обліковий запис", isPresented: Binding(
            get: { environment.accountNotice != nil },
            set: { if !$0 { environment.accountNotice = nil } }
        )) {
            Button("Гаразд", role: .cancel) {}
        } message: {
            Text(environment.accountNotice ?? "")
        }
        .alert("Бібліотека", isPresented: Binding(
            get: { environment.authenticatedActionMessage != nil },
            set: { if !$0 { environment.authenticatedActionMessage = nil } }
        )) {
            Button("Гаразд", role: .cancel) {}
        } message: {
            Text(environment.authenticatedActionMessage ?? "")
        }
    }

    // UIKit lets a view controller present one modal at a time, and the
    // reader is a full-screen cover over this view: a sheet raised here while
    // a book is open never shows (or pops up only after the book is closed).
    // ReaderView presents the same sign-in sheet itself, so this one waits
    // until the reader is gone.
    private var showsRootAuthentication: Binding<Bool> {
        Binding(
            get: { environment.showsAuthentication && !environment.isReaderPresented },
            set: { if !$0 { environment.showsAuthentication = false } }
        )
    }

    private var preferredColorScheme: ColorScheme? {
        switch appearanceMode {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }
}

private struct PhoneRootView: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        TabView(selection: $environment.selectedTab) {
            CatalogNavigationView()
                .tabItem {
                    Label("Каталог", systemImage: "books.vertical")
                        .accessibilityIdentifier("tab_catalog")
                }
                .tag(RootTab.catalog)

            NavigationStack { LibraryView() }
                .tabItem {
                    Label("Бібліотека", systemImage: "bookmark")
                        .accessibilityIdentifier("tab_library")
                }
                .tag(RootTab.library)

            ProfileNavigationStack(account: environment.account)
                .tabItem {
                    Label("Профіль", systemImage: "person.crop.circle")
                        .accessibilityIdentifier("tab_profile")
                }
                .tag(RootTab.profile)
        }
    }
}

private struct TabletRootView: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        NavigationSplitView {
            List {
                sidebarButton("Каталог", systemImage: "books.vertical", tab: .catalog)
                sidebarButton("Бібліотека", systemImage: "bookmark", tab: .library)
                sidebarButton("Профіль", systemImage: "person.crop.circle", tab: .profile)
            }
            .navigationTitle("Беринда")
        } content: {
            switch environment.selectedTab {
            case .catalog:
                TabletCatalogColumn(
                    repository: environment.catalogRepository,
                    recentlyViewed: environment.recentlyViewed,
                    selection: $environment.tabletCatalogSelection
                )
            case .library:
                NavigationStack { LibraryView() }
            case .profile:
                ProfileNavigationStack(account: environment.account)
            }
        } detail: {
            switch environment.selectedTab {
            case .catalog:
                NavigationStack {
                    switch environment.tabletCatalogSelection {
                    case let .work(work):
                        WorkDetailView(work: work, repository: environment.catalogRepository)
                    case let .linkedWork(identifier):
                        LinkedWorkView(identifier: identifier, repository: environment.catalogRepository)
                    case let .topics(readableOnly):
                        TopicListView(readableOnly: readableOnly)
                    case let .author(id, name):
                        AuthorView(id: id, name: name, repository: environment.catalogRepository)
                    case let .periodicals(readableOnly):
                        PeriodicalListView(readableOnly: readableOnly)
                    case let .periodical(id, name):
                        PeriodicalView(
                            identifier: id.uuidString.lowercased(),
                            name: name,
                            repository: environment.catalogRepository
                        )
                    case nil:
                        ContentUnavailableView(
                            "Оберіть твір",
                            systemImage: "books.vertical",
                            description: Text("Відомості про твір і його видання відкриються тут.")
                        )
                    }
                }
                .id(environment.tabletCatalogSelection)
            case .library:
                ContentUnavailableView("Бібліотека", systemImage: "bookmark")
            case .profile:
                ContentUnavailableView("Профіль", systemImage: "person.crop.circle")
            }
        }
    }

    private func sidebarButton(_ title: LocalizedStringKey, systemImage: String, tab: RootTab) -> some View {
        Button {
            environment.selectedTab = tab
        } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .listRowBackground(environment.selectedTab == tab ? BeryndaColor.surface : Color.clear)
        .accessibilityAddTraits(environment.selectedTab == tab ? .isSelected : [])
    }
}

private struct CatalogNavigationView: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        NavigationStack(path: $environment.catalogPath) {
            CatalogView()
                .navigationDestination(for: CatalogDestination.self) { destination in
                    switch destination {
                    case let .work(work):
                        WorkDetailView(
                            work: work,
                            repository: environment.catalogRepository
                        )
                    case let .linkedWork(identifier):
                        LinkedWorkView(
                            identifier: identifier,
                            repository: environment.catalogRepository
                        )
                    case let .topics(readableOnly):
                        TopicListView(readableOnly: readableOnly)
                    case let .author(id, name):
                        AuthorView(id: id, name: name, repository: environment.catalogRepository)
                    case let .periodicals(readableOnly):
                        PeriodicalListView(readableOnly: readableOnly)
                    case let .periodical(id, name):
                        PeriodicalView(
                            identifier: id.uuidString.lowercased(),
                            name: name,
                            repository: environment.catalogRepository
                        )
                    }
                }
        }
    }
}

/// The Profile tab's stack, rebuilt when the session changes: a screen
/// pushed for one account (security, deletion) must not outlive it.
private struct ProfileNavigationStack: View {
    @ObservedObject var account: AccountViewModel

    var body: some View {
        NavigationStack { ProfileView() }
            .id(account.state)
    }
}
