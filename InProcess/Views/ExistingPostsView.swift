import AVKit
import SwiftUI

/// Authenticated read-only view of the signed-in artist's existing Moments on In Process.
struct ExistingPostsView: View {
    @Bindable var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var selected: TimelineResponse.Moment?

    private var profileURL: URL? {
        guard let address = model.identity?.artistAddress, !address.isEmpty else { return nil }
        return URL(string: "https://inprocess.world/\(address)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                DisplayTitle(lines: ["Your", "posts."]).appear(0)
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    if let name = model.identity?.displayName, !name.isEmpty {
                        Text(name).font(Theme.callout).foregroundStyle(Theme.secondaryText)
                    }
                    Spacer(minLength: 8)
                    if let profileURL {
                        Link(destination: profileURL) {
                            HStack(spacing: 4) {
                                Text("[").accessibilityHidden(true)
                                Text("Open on web")
                                Text("]").accessibilityHidden(true)
                            }
                            .font(Theme.note)
                            .foregroundStyle(Theme.gold)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("openProfileOnWeb")
                    }
                }
                .appear(1)
            }

            if model.loadingPosts && model.posts.isEmpty {
                HStack(spacing: 12) {
                    ProgressView().tint(Theme.ink)
                    Text("Loading your posts…").font(Theme.callout).foregroundStyle(Theme.secondaryText)
                }
                .padding(.vertical, 24)
                .accessibilityIdentifier("loadingPosts")
            } else if let error = model.postsError, model.posts.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(Theme.callout)
                        .foregroundStyle(Theme.error)
                        .accessibilityIdentifier("postsError")
                    Button("Try again") { Task { await model.loadPosts(reset: true) } }
                        .buttonStyle(SecondaryButtonStyle())
                        .accessibilityIdentifier("retryPosts")
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .themeCard()
            } else if model.hasLoadedPosts && model.posts.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Image("Squiggle")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 40, height: 40)
                        .foregroundStyle(Theme.ink)
                        .accessibilityHidden(true)
                    Text("No posts yet").font(Theme.headline)
                    Text("Moments published to your In Process account will appear here.")
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.secondaryText)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .themeCard()
                .accessibilityIdentifier("emptyPosts")
            } else if !model.posts.isEmpty {
                grid
                if let error = model.postsError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.error)
                        .accessibilityIdentifier("postsError")
                }
                if model.hasMorePosts {
                    Button {
                        Task { await model.loadPosts(reset: false) }
                    } label: {
                        HStack(spacing: 10) {
                            if model.loadingPosts { ProgressView().tint(Theme.ink) }
                            Text(model.loadingPosts ? "Loading more…" : "Load more")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(model.loadingPosts)
                    .accessibilityIdentifier("loadMorePosts")
                }
            }
        }
        .task {
            await model.loadPosts(reset: true)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await model.loadPosts(reset: true) }
            }
        }
        .sheet(item: $selected) { moment in
            ExistingPostDetail(moment: moment)
        }
    }

    private var grid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
            ForEach(Array(model.posts.enumerated()), id: \.element.id) { index, moment in
                Button { selected = moment } label: {
                    PostTile(moment: moment, reloadToken: model.postsRefreshToken)
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel(moment.title)
                .accessibilityIdentifier("postItem-\(index)")
            }
        }
        .accessibilityIdentifier("postsGrid")
    }
}

private struct MomentImage<Content: View, Loading: View, Fallback: View>: View {
    let url: URL?
    let reloadToken: UUID
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let loading: () -> Loading
    @ViewBuilder let fallback: (@escaping () -> Void) -> Fallback

    @State private var loaded: UIImage?
    @State private var loadedURL: URL?
    @State private var failed = false
    @State private var retryCount = 0

    var body: some View {
        Group {
            if let loaded, loadedURL == url {
                content(Image(uiImage: loaded))
            } else if failed || url == nil {
                fallback {
                    failed = false
                    retryCount += 1
                }
            } else {
                loading()
            }
        }
        .task(id: "\(url?.absoluteString ?? "")-\(retryCount)") {
            await fetch()
        }
        .onChange(of: reloadToken) { _, _ in
            if (loaded == nil || loadedURL != url) && failed {
                failed = false
                retryCount += 1
            }
        }
    }

    private func fetch() async {
        if loadedURL != url {
            loaded = nil
            loadedURL = nil
            failed = false
        }
        guard loaded == nil, let url else { return }
        if url.isFileURL {
            if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                loaded = image
                loadedURL = url
            } else {
                failed = true
            }
            return
        }
        let delays: [Duration] = [.seconds(1), .seconds(2.5)]
        for attempt in 0...delays.count {
            if Task.isCancelled { return }
            var request = URLRequest(url: url)
            request.cachePolicy = attempt == 0 ? .returnCacheDataElseLoad : .reloadIgnoringLocalCacheData
            request.timeoutInterval = 30
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
               let image = UIImage(data: data) {
                loaded = image
                loadedURL = url
                failed = false
                return
            }
            if attempt < delays.count {
                try? await Task.sleep(for: delays[attempt])
            }
        }
        if !Task.isCancelled { failed = true }
    }
}

private struct PostTile: View {
    let moment: TimelineResponse.Moment
    let reloadToken: UUID

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                MomentImage(url: moment.mediaURL, reloadToken: reloadToken) { image in
                    image.resizable().scaledToFill()
                } loading: {
                    Theme.line.opacity(0.45)
                } fallback: { _ in
                    placeholder
                }
            }
            .background(Theme.line.opacity(0.35))
            .overlay(alignment: .bottomTrailing) {
                if moment.isVideo {
                    Image(systemName: "play.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.onInk)
                        .frame(width: 20, height: 20)
                        .background(Theme.ink.opacity(0.75), in: Circle())
                        .padding(5)
                        .accessibilityHidden(true)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.line, lineWidth: 0.5))
            .contentShape(Rectangle())
    }

    private var placeholder: some View {
        VStack(spacing: 6) {
            Image(systemName: moment.isVideo ? "video" : "photo")
                .font(.system(size: 18))
                .foregroundStyle(Theme.secondaryText)
            if moment.title != "Untitled" {
                Text(moment.title)
                    .font(Theme.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface)
    }
}

private struct ExistingPostDetail: View {
    let moment: TimelineResponse.Moment
    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = UUID()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let videoURL = moment.videoPlaybackURL {
                        MomentVideoPlayer(url: videoURL)
                            .padding(.bottom, 6)
                    } else if moment.mediaURL != nil {
                        MomentImage(url: moment.mediaURL, reloadToken: reloadToken) { image in
                            image
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: 420)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
                                .shadow(color: Theme.ink.opacity(0.12), radius: 12, y: 6)
                        } loading: {
                            RoundedRectangle(cornerRadius: Theme.cardRadius)
                                .fill(Theme.line.opacity(0.4))
                                .frame(height: 280)
                                .overlay { ProgressView().tint(Theme.ink) }
                        } fallback: { retry in
                            VStack(spacing: 12) {
                                Image(systemName: "photo")
                                    .font(.system(size: 24))
                                    .foregroundStyle(Theme.secondaryText)
                                Text("Could not load image")
                                    .font(Theme.footnote)
                                    .foregroundStyle(Theme.secondaryText)
                                Button("Try again", action: retry)
                                    .buttonStyle(SecondaryButtonStyle())
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 200)
                            .themeCard()
                        }
                        .padding(.bottom, 6)
                    }

                    Text(moment.title)
                        .font(Theme.display)
                        .tracking(-0.8)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("postDetailTitle")

                    VStack(alignment: .leading, spacing: 4) {
                        if let date = moment.publishedDate {
                            Text(date.formatted(date: .abbreviated, time: .shortened))
                                .font(Theme.footnote)
                                .foregroundStyle(Theme.secondaryText)
                                .accessibilityIdentifier("postDetailDate")
                        }
                        if let collectionName = moment.collectionName {
                            Text(collectionName)
                                .font(Theme.footnote)
                                .foregroundStyle(Theme.secondaryText)
                                .accessibilityIdentifier("postDetailCollection")
                        }
                    }

                    if let description = moment.detailDescription {
                        Text(description)
                            .font(Theme.body)
                            .foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("postDetailDescription")
                    }

                    if let url = moment.websiteURL {
                        Link("View on In Process", destination: url)
                            .buttonStyle(PrimaryButtonStyle())
                            .padding(.top, 8)
                            .accessibilityIdentifier("viewPostOnInProcess")
                    }
                }
                .font(Theme.body)
                .foregroundStyle(Theme.ink)
                .buttonStyle(LinkButtonStyle())
                .padding(24)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Theme.paper)
            .navigationTitle("Post")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("closePostDetail")
                }
            }
        }
        .tint(Theme.ink)
    }
}

private struct MomentVideoPlayer: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
            } else {
                RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .fill(Theme.line.opacity(0.4))
                    .overlay { ProgressView().tint(Theme.ink) }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 360)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .shadow(color: Theme.ink.opacity(0.12), radius: 12, y: 6)
        .accessibilityIdentifier("postDetailVideo")
        .onAppear {
            if player == nil {
                player = AVPlayer(url: url)
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
