import SwiftUI
import UniformTypeIdentifiers
import FineWineCore

/// Both kinds of list use the same explicit confirmation, but only KK has a sharing switch.
struct ShaderPreparationCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @ObservedObject private var scheduler = ShaderPreparationScheduler.shared
    @AppStorage(ShaderPreparation.prepareKey) private var prepares = false

    var body: some View {
        let hasFEX = model.prefixes.contains(where: \.isFEXMetadataPrefix)
        Card(title: l10n.tr("shaderprep.card"), symbol: "wand.and.stars", footnote: hasFEX ? nil : l10n.tr("shaderprep.footnote")) {
            Toggle(isOn: $prepares) {
                Text(l10n.tr("shaderprep.prepare_title"))
                Text(l10n.tr("shaderprep.prepare_desc"))
            }
            .onChange(of: prepares) { _, on in if !on { scheduler.stop() } }
            if prepares {
                ForEach(model.prefixes) { prefix in
                    if scheduler.scope.localRuntime(for: prefix, localRoot: model.service.paths.prefixes,
                                                    runtimeFor: model.runtime(for:)) != nil {
                        localSelection(for: prefix)
                            .disabled(scheduler.reviewingList || model.isRunning(prefix)
                                      || model.busy[prefix.id] != nil || model.copies[prefix.id] != nil)
                    }
                }
            }
            if scheduler.scope.showsSharedOptions(in: model.prefixes) {
                Divider()
                ShaderSharingOptions()
            }
            if !scheduler.status.isEmpty {
                Label(scheduler.status, systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func localSelection(for prefix: Prefix) -> some View {
        if let list = scheduler.localOffers[prefix.id] {
            ShaderOfferRow(prefix: prefix, from: l10n.tr("drive.this_mac"), pipelines: list.pipelines,
                           cancel: { scheduler.discardDXMTOffer(for: prefix.id) }) {
                scheduler.takeDXMT(list, for: prefix.id)
            }
        } else {
            Row(label: l10n.tr("shaderprep.notify_title", prefix.name), detail: l10n.tr("drive.this_mac") + " · .dxmtrecipe") {
                Button(l10n.tr("command.browse")) { browse(for: prefix) }.fwButton().controlSize(.small)
            }
        }
    }

    private func browse(for prefix: Prefix) {
        let panel = NSOpenPanel()
        panel.message = l10n.tr("shaderprep.notify_title", prefix.name)
        panel.directoryURL = model.service.paths.root
        panel.allowedContentTypes = [UTType(filenameExtension: "dxmtrecipe") ?? .json]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK else { return }
        scheduler.reviewDXMT(for: prefix.id, files: panel.urls)
    }
}

/// Never instantiated in the isolated build or for an FEX-only installation.
private struct ShaderSharingOptions: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @ObservedObject private var scheduler = ShaderPreparationScheduler.shared
    @AppStorage(ShaderPreparation.iCloudKey) private var syncs = false
    @State private var available = false

    var body: some View {
        Toggle(isOn: $syncs) {
            Text(l10n.tr("shaderprep.icloud_title"))
            Text(available ? l10n.tr("shaderprep.icloud_desc") : l10n.tr("shaderprep.icloud_unavailable"))
        }
        .disabled(!available && !syncs)
        .onAppear { available = ShaderListSync.defaultCloudRoot() != nil }
        .onChange(of: syncs) { _, on in if !on { scheduler.stopSharing() } }
        if syncs {
            ForEach(model.prefixes) { prefix in
                if !prefix.metadata.looksLikeRunnerPrefix, let offer = scheduler.offers[prefix.id] {
                    ShaderOfferRow(prefix: prefix, from: offer.fromName, pipelines: offer.pipelines) {
                        scheduler.takeOffer(for: prefix.id, mark: offer.mark)
                    }
                    .disabled(model.isRunning(prefix))
                }
            }
        }
    }
}

private struct ShaderOfferRow: View {
    let prefix: Prefix
    let from: String
    let pipelines: Int
    var cancel: (() -> Void)?
    let take: () -> Void

    var body: some View {
        HStack {
            Text(tr("shaderprep.offer", prefix.name, from, "\(pipelines)")).font(.callout)
            Spacer()
            if let cancel { Button(tr("app.cancel"), action: cancel).fwButton().controlSize(.small) }
            Button(tr("shaderprep.notify_import"), action: take).fwButton().controlSize(.small)
        }
    }
}
