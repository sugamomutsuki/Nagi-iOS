import SwiftUI

private enum LibraryPage: Hashable { case folders, recent, settings, search }

private extension View {
    /// Search belongs to the bottom tab bar, never to these navigation stacks.
    func libraryNavigation() -> some View {
        scrollEdgeEffectStyle(.soft, for: .top)
            .toolbar(removing: .search)
    }
}

private struct VideoActions {
    let play: (Movie) -> Void
    let info: (Movie) -> Void
    let add: (String?) -> Void
    let remove: (LibraryFolder) -> Void
}

private struct LibraryOrder {
    let key: String
    let ascending: Bool

    private func precedes(_ a: (String, Int64, Date), _ b: (String, Int64, Date)) -> Bool {
        if key == "size", a.1 != b.1 { return ascending ? a.1 < b.1 : a.1 > b.1 }
        if key == "date", a.2 != b.2 { return ascending ? a.2 < b.2 : a.2 > b.2 }
        return a.0.localizedStandardCompare(b.0) == (ascending ? .orderedAscending : .orderedDescending)
    }
    func videos(_ movies: [Movie]) -> [Movie] {
        movies.sorted { precedes(($0.name, $0.size, $0.modified), ($1.name, $1.size, $1.modified)) }
    }
    func folders(_ folders: [LibraryFolder]) -> [LibraryFolder] {
        folders.sorted { precedes(($0.name, $0.size, $0.modified), ($1.name, $1.size, $1.modified)) }
    }
}

struct LibraryTabs: View {
    @EnvironmentObject var library: VideoLibrary
    @Environment(\.scenePhase) private var phase
    @State private var page: LibraryPage = .folders
    @State private var returnPage: LibraryPage = .folders
    @State private var folderPath: [String] = []
    @State private var picking = false
    @State private var pickedFolder: URL?
    @State private var replaceID: String?
    @State private var removing: LibraryFolder?
    @State private var details: Movie?
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @AppStorage(NagiKeys.sort) private var sort = "name"
    @AppStorage(NagiKeys.ascending) private var ascending = true
    let play: (Movie, [Movie]) -> Void

    private var order: LibraryOrder { .init(key: sort, ascending: ascending) }
    private var actions: VideoActions {
        VideoActions(play: { movie in
            let queue = library.folder(movie.parentID)?.videos ?? [movie]
            play(movie, order.videos(queue))
        }, info: { movie in
            searchFocused = false
            details = movie
        }, add: { id in
            pickedFolder = nil
            replaceID = id
            picking = true
        }, remove: { removing = $0 })
    }

    var body: some View {
        TabView(selection: $page) {
            Tab("文件夹", systemImage: "folder", value: LibraryPage.folders) {
                NavigationStack(path: $folderPath) {
                    FolderScreen(folderID: nil, actions: actions)
                        .navigationDestination(for: String.self) { id in
                            FolderScreen(folderID: id, actions: actions)
                        }
                }
            }
            Tab("最近播放", systemImage: "clock", value: LibraryPage.recent) {
                NavigationStack { RecentsScreen(actions: actions) }
            }
            Tab("设置", systemImage: "gearshape", value: LibraryPage.settings) {
                NavigationStack { SettingsView().libraryNavigation() }
            }
            Tab(value: LibraryPage.search, role: .search) {
                NavigationStack {
                    MovieSearch(query: query, order: order, actions: actions) {
                        if page == .search { page = returnPage }
                    }
                    // Keep the title in a fixed slot as the bottom search field expands.
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .principal) {
                            Text("搜索")
                                .font(.headline)
                                .opacity(searchFocused ? 0 : 1)
                                .animation(.easeInOut(duration: 0.2), value: searchFocused)
                                .accessibilityAddTraits(.isHeader)
                                .accessibilityHidden(searchFocused)
                        }
                    }
                }
                // A TabView-wide field can also appear when pulling down other pages.
                .searchable(text: $query, prompt: "搜索全部文件夹")
                .searchFocused($searchFocused)
                .searchPresentationToolbarBehavior(.avoidHidingContent)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
        }
        // Keep the native field expansion. A tab-local search can collapse in
        // place, so remember the actual origin, including the existing folder path.
        .tabViewSearchActivation(.searchTabSelection)
        .onChange(of: page) { previous, current in
            if current == .search {
                returnPage = previous
            } else {
                searchFocused = false
                query = ""
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(ProbeScreen.requests) { request in
            switch request {
            case .details(let movie): details = movie
            case .recent: page = .recent
            case .settings: page = .settings
            case .search: page = .search
            case .searchText(let text): query = text
            case .focusSearch(let focused): searchFocused = focused
            case .library: page = .folders
            default: break
            }
        }
        #endif
        .task { library.start() }
        .onChange(of: phase) { previous, next in
            if next == .active && previous != .active && !picking { library.refresh() }
        }
        .sheet(isPresented: $picking, onDismiss: {
            // Complete dismissal before presenting any access or duplicate alerts.
            if let pickedFolder {
                library.mount([pickedFolder], replacing: replaceID)
            }
            pickedFolder = nil
            replaceID = nil
        }) {
            FolderPicker { url in
                pickedFolder = url
                picking = false
            }
            .ignoresSafeArea()
        }
        .allowsHitTesting(details == nil)
        .accessibilityHidden(details != nil)
        .overlay {
            if let movie = details {
                MovieInfoSheet(url: movie.url, close: { details = nil })
                    .ignoresSafeArea(.keyboard)
                    .id(movie.id)
            }
        }
        .alert("文件夹", isPresented: Binding(get: { library.notice != nil }, set: { if !$0 { library.notice = nil } })) {
            Button("好") { library.notice = nil }
        } message: { Text(library.notice ?? "") }
        .alert("取消挂载「\(removing?.name ?? "")」？",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { item in
            Button("取消挂载", role: .destructive) { library.remove(item.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("只移除访问授权和该文件夹的播放记录，原文件会保留。")
        }
    }
}

private struct FolderScreen: View {
    @EnvironmentObject private var library: VideoLibrary
    @AppStorage(NagiKeys.grid) private var grid = true
    @AppStorage(NagiKeys.sort) private var sort = "name"
    @AppStorage(NagiKeys.ascending) private var ascending = true
    let folderID: String?
    let actions: VideoActions
    private var folder: LibraryFolder? { library.folder(folderID ?? LibraryFolder.localID) }
    private var order: LibraryOrder { .init(key: sort, ascending: ascending) }
    private var folders: [LibraryFolder] {
        if folderID == nil { return order.folders(library.homeFolders) }
        return order.folders(folder?.children.compactMap { library.folder($0) } ?? [])
    }

    var body: some View {
        let children = folders
        let movies = order.videos(folderID == nil ? library.homeVideos : (folder?.videos ?? []))
        ScrollView {
            if !children.isEmpty || !movies.isEmpty {
                LibraryItems(folders: children, movies: movies, grid: grid, actions: actions)
                if folderID == nil, movies.isEmpty, children.count == 1,
                   let starter = children.first, starter.id == LibraryFolder.localID + "/视频",
                   starter.count == 0, !starter.unavailable, !library.scanning {
                    Text("将视频放入「文件」中的「我的 iPhone」→「Nagi」，或轻点右上角的加号选择其他文件夹。")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 320).padding(24)
                }
            } else {
                Color.clear.frame(height: 1)
            }
        }
        .overlay {
            if children.isEmpty && movies.isEmpty {
                if library.scanning {
                    ProgressView("正在读取文件夹")
                } else if folder == nil || folder?.unavailable == true {
                    ContentUnavailableView("文件夹不可用", systemImage: "folder.badge.questionmark",
                                           description: Text("请检查文件夹位置和访问权限。"))
                } else if folderID == nil {
                    ContentUnavailableView {
                        Label("还没有视频", systemImage: "film")
                    } description: {
                        Text("在「文件」中，将视频放入「我的 iPhone」下的 Nagi 文件夹，或选择其他文件夹原地播放。")
                    } actions: {
                        Button("选择文件夹") { actions.add(nil) }
                            .buttonStyle(.glassProminent)
                    }
                } else {
                    ContentUnavailableView("没有视频", systemImage: "film",
                                           description: Text("添加视频后，下拉即可刷新。"))
                }
            }
        }
        .background {
            if grid { FolderBackdrop() }
        }
        .refreshable { await library.waitForRefresh() }
        .navigationTitle(folderID == nil ? "文件夹" : (folder?.name ?? "文件夹"))
        .navigationBarTitleDisplayMode(folderID == nil ? .large : .inline)
        .libraryNavigation()
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if folderID == nil {
                    Button("添加文件夹", systemImage: "plus") { actions.add(nil) }
                }
                Menu {
                    Picker("显示方式", selection: $grid) {
                        Label("列表", systemImage: "list.bullet").tag(false)
                        Label("网格", systemImage: "square.grid.2x2").tag(true)
                    }
                    Picker("排序方式", selection: $sort) {
                        Text("名称").tag("name")
                        Text("大小").tag("size")
                        Text("修改时间").tag("date")
                    }
                    Picker("顺序", selection: $ascending) {
                        Label("升序", systemImage: "arrow.up").tag(true)
                        Label("降序", systemImage: "arrow.down").tag(false)
                    }
                    Divider()
                    Button("刷新", systemImage: "arrow.clockwise") { library.refresh() }
                } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("显示与排序")
            }
        }
    }
}

private struct RecentsScreen: View {
    @EnvironmentObject private var library: VideoLibrary
    @State private var clear = false
    let actions: VideoActions

    var body: some View {
        let movies = library.recent
        List {
            ForEach(movies) { movie in
                VideoCell(movie: movie, grid: false, recent: true, actions: actions)
                    .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
                    .swipeActions {
                        Button("移除", systemImage: "trash", role: .destructive) { library.forget(movie) }
                    }
            }
        }
        .listStyle(.plain)
        .overlay {
            if movies.isEmpty {
                if library.scanning { ProgressView() }
                else { ContentUnavailableView("暂无播放记录", systemImage: "clock") }
            }
        }
        .navigationTitle("最近播放")
        .libraryNavigation()
        .toolbar {
            if library.hasHistory {
                Button("清空") { clear = true }
            }
        }
        .alert("清空所有播放记录？", isPresented: $clear) {
            Button("清空", role: .destructive) { library.clearHistory() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("同时清除所有影片的续播进度，原文件会保留。")
        }
    }
}

private struct MovieSearch: View {
    @EnvironmentObject private var library: VideoLibrary
    @Environment(\.isSearching) private var isSearching
    #if DEBUG && targetEnvironment(simulator)
    @Environment(\.dismissSearch) private var dismissSearch
    #endif
    @AppStorage(NagiKeys.grid) private var grid = true
    let query: String
    let order: LibraryOrder
    let actions: VideoActions
    let onCancel: () -> Void

    var body: some View {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = order.videos(library.find(key))
        ScrollView {
            LibraryItems(folders: [], movies: matches, grid: grid, actions: actions, showLocation: true)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollDismissesKeyboard(.interactively)
        // Keyboard dismissal only changes focus. End the tab session on cancellation.
        .onChange(of: isSearching) { _, active in
            if !active { onCancel() }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(ProbeScreen.requests) { request in
            if case .cancelSearch = request { dismissSearch() }
        }
        #endif
        .overlay {
            if key.isEmpty {
                ContentUnavailableView("搜索影片", systemImage: "magnifyingglass",
                                       description: Text("输入影片名称以搜索所有文件夹"))
                    .allowsHitTesting(false)
            } else if matches.isEmpty {
                if library.scanning { ProgressView() }
                else { ContentUnavailableView.search(text: key) }
            }
        }
    }
}

private struct LibraryItems: View {
    @EnvironmentObject private var library: VideoLibrary
    let folders: [LibraryFolder]
    let movies: [Movie]
    let grid: Bool
    let actions: VideoActions
    var showLocation = false

    var body: some View {
        let columns = grid ? Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: 2)
                           : [GridItem(.flexible())]
        LazyVGrid(columns: columns, alignment: .leading, spacing: grid ? 19 : 0) {
            ForEach(folders) { item in
                let mounted = library.isMount(item.id)
                folderLink(item, mounted: mounted)
                    .buttonStyle(.plain)
                    .contextMenu {
                        if mounted {
                            if item.unavailable {
                                Button("重新授权", systemImage: "folder.badge.plus") { actions.add(item.id) }
                            }
                            Button("取消挂载", systemImage: "folder.badge.minus", role: .destructive) {
                                actions.remove(item)
                            }
                        }
                    }
                    .padding(.vertical, grid ? 0 : 11)
                    .overlay(alignment: .bottom) { if !grid { Divider() } }
            }
            ForEach(movies) { movie in
                VideoCell(movie: movie, grid: grid, recent: false, actions: actions, showLocation: showLocation)
                    .padding(.vertical, grid ? 0 : 11)
                    .overlay(alignment: .bottom) { if !grid { Divider() } }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder private func folderLink(_ item: LibraryFolder, mounted: Bool) -> some View {
        if item.unavailable {
            Button {
                if mounted { actions.add(item.id) }
                else { library.refresh() }
            } label: { FolderCell(item: item, grid: grid, mounted: mounted, busy: library.scanning) }
                .disabled(library.scanning)
        } else {
            NavigationLink(value: item.id) {
                FolderCell(item: item, grid: grid, mounted: mounted, busy: false)
            }
        }
    }
}

private struct FolderBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            Color(uiColor: .systemBackground)
            if !reduceTransparency {
                LinearGradient(colors: [
                    Color(red: 0.32, green: 0.68, blue: 1).opacity(dark ? 0.20 : 0.22),
                    Color(red: 0.60, green: 0.57, blue: 1).opacity(dark ? 0.13 : 0.08),
                    Color(red: 1, green: 0.60, blue: 0.76).opacity(dark ? 0.07 : 0.16)
                ], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private struct FolderCell: View {
    let item: LibraryFolder
    let grid: Bool
    let mounted: Bool
    let busy: Bool

    private var icon: some View {
        Image(systemName: item.unavailable && !busy ? "folder.badge.questionmark" : "folder.fill")
            .resizable().scaledToFit()
            .foregroundStyle(Color.blue.gradient)
            .frame(width: grid ? 28 : 48, height: grid ? 24 : 40)
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.name)
                .font(grid ? .subheadline.weight(.semibold) : .body)
                .foregroundStyle(.primary)
                .lineLimit(1).truncationMode(.middle)
            Group {
                if busy {
                    Text("正在读取…")
                } else if item.unavailable {
                    Text(mounted ? "轻点重新授权" : "轻点重试").foregroundStyle(.orange)
                } else {
                    Text("\(item.count) 个视频")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        if grid {
            VStack(alignment: .leading, spacing: 0) {
                icon
                Spacer(minLength: 20)
                title
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
            .contentShape(.interaction, .rect(cornerRadius: 20))
            .contentShape(.contextMenuPreview, .rect(cornerRadius: 20))
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 20))
        } else {
            HStack(spacing: 14) {
                icon
                title
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
    }
}

private struct VideoCell: View {
    @EnvironmentObject private var library: VideoLibrary
    let movie: Movie
    let grid: Bool
    let recent: Bool
    let actions: VideoActions
    var showLocation = false

    private var secondary: String {
        if recent, let record = library.entry(movie) {
            if record.finished { return "已播完" }
            let value = Int(min(Double(Int32.max), max(0, ceil(record.duration - record.position))))
            let formatted = value >= 3600
                ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
                : String(format: "%d:%02d", value / 60, value % 60)
            return "剩余 " + formatted
        }
        let size = ByteCountFormatter.string(fromByteCount: movie.size, countStyle: .file)
        if movie.modified == .distantPast { return size }
        return size + " · " + movie.modified.formatted(date: .numeric, time: .omitted)
    }

    var body: some View {
        let layout = grid ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        Button { actions.play(movie) } label: {
            layout {
                VideoPoster(movie: movie)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(width: grid ? nil : 112)
                    .overlay(alignment: .bottom) {
                        if let entry = library.entry(movie), entry.fraction > 0 {
                            GeometryReader { proxy in
                                ZStack(alignment: .leading) {
                                    Color.black.opacity(0.24)
                                    Color.accentColor.frame(width: proxy.size.width * CGFloat(entry.fraction))
                                }
                            }
                            .frame(height: 3)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: grid ? 13 : 9, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(movie.name).font(grid ? .subheadline.weight(.medium) : .body)
                        .foregroundStyle(.primary)
                        .lineLimit(2).truncationMode(.middle)
                    if showLocation {
                        Label(library.folder(movie.parentID)?.name ?? movie.url.deletingLastPathComponent().lastPathComponent,
                              systemImage: "folder")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(secondary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if !grid { Spacer(minLength: 0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("影片信息", systemImage: "info.circle") { actions.info(movie) }
            if recent {
                Button("移除播放记录", systemImage: "trash", role: .destructive) { library.forget(movie) }
            }
        }
    }
}
