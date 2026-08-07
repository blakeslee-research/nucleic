import SwiftUI
import NucleicCore

/// Packages associated with the repository. GitHub's package endpoint is intentionally queried on
/// disclosure: it may require an additional token scope and isn't useful in the normal overview.
struct GitHubPackagesCard: View {
    let root: String

    @Environment(AppStore.self) private var store

    @State private var expanded = false
    @State private var packages: [GitHubPackage] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 10)
                        Text("Packages")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 8)
                if expanded, loaded {
                    Button { Task { await loadPackages() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(loading)
                    .help("Refresh packages")
                }
            }
            if expanded { content }
        }
        .task(id: expanded) {
            guard expanded, !loaded, !loading else { return }
            await loadPackages()
        }
    }

    @ViewBuilder private var content: some View {
        if loading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading packages…")
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.vertical, 4)
        } else if let errorMessage {
            HStack(spacing: 8) {
                Text(errorMessage).font(.caption).foregroundStyle(.secondary)
                Button("Retry") { Task { await loadPackages() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else if packages.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("No packages linked to this repository.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("Container images may require the read:packages scope.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(packages.enumerated()), id: \.element.id) { index, package in
                    if index > 0 { Divider() }
                    GitHubPackageRow(package: package)
                }
            }
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
        }
    }

    @MainActor private func loadPackages() async {
        loading = true
        errorMessage = nil
        do {
            packages = try await store.githubListPackages(root: root)
            loaded = true
        } catch {
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

private struct GitHubPackageRow: View {
    let package: GitHubPackage

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol(for: package.packageType))
                .font(.callout).foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(package.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                HStack(spacing: 5) {
                    Text(package.packageType)
                    if let count = package.versionCount {
                        Text("·")
                        Text("\(count) \(count == 1 ? "version" : "versions")")
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let visibility = package.visibility {
                GitHubPill(text: visibility.capitalized)
            }
            if let url = package.htmlURL.flatMap(URL.init(string:)) {
                Link(destination: url) { Image(systemName: "arrow.up.forward.app") }
                    .font(.caption).foregroundStyle(.secondary)
                    .help("Open package on GitHub")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func symbol(for type: String) -> String {
        switch type.lowercased() {
        case "container": "shippingbox"
        case "npm": "curlybraces.square"
        case "maven": "cup.and.saucer"
        case "nuget": "shippingbox.fill"
        case "rubygems", "rubygem": "diamond"
        default: "shippingbox"
        }
    }
}
