import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import CoreTransferable
import UIKit
import UniformTypeIdentifiers
#endif
import OverlookDevice

struct VirtualMediaPanel: View {
    var library: MediaLibrary
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @State private var dropping = false
    #elseif os(iOS) || os(visionOS)
    @State private var importingFiles = false
    @State private var exportingFile = false
    @State private var export: MediaStagedFile?
    @State private var filesError: String?
    private enum LinkField { case url, name }
    @FocusState private var linkField: LinkField?
    #endif
    @State private var addingLink = false
    @State private var link = ""
    @State private var remoteName = ""
    @State private var pending: MediaAction?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let state = library.snapshot {
                if state.mounted {
                    mounted(state)
                } else if state.canManage {
                    browser(state)
                } else if state.busy {
                    placeholder("Drive in use", "Another transfer or storage operation is in progress. Refresh when it finishes.", "clock")
                } else {
                    placeholder("Drive unavailable", "Check Virtual Media and USB Storage in the GL.iNet console, then refresh.", "externaldrive.badge.exclamationmark")
                }
            } else if library.working {
                ProgressView(library.activity ?? "Reading drive…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                placeholder(library.error == nil ? "Refresh drive" : "Check the drive",
                            library.error ?? library.notice ?? "Refresh to see your files.", "externaldrive.badge.exclamationmark")
            }
            Divider()
            footer
        }
        #if os(macOS)
        .frame(width: 586, height: 516)
        .background(Color(nsColor: .windowBackgroundColor))
        .interactiveDismissDisabled(library.working)
        #elseif os(iOS) || os(visionOS)
        .presentationSizing(.form)
        .background(Color(uiColor: .systemBackground))
        .interactiveDismissDisabled(library.working || export != nil)
        .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): library.upload(urls)
            case .failure(let error): filesError = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $exportingFile, item: export, defaultFilename: export?.url.lastPathComponent) { result in
            export = nil
            switch result {
            case .success: library.didExport()
            case .failure(let error): filesError = error.localizedDescription
            }
        } onCancellation: {
            export = nil
        }
        .alert("Files", isPresented: Binding(
            get: { filesError != nil }, set: { if !$0 { filesError = nil } }
        ), presenting: filesError) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        #endif
        .sheet(isPresented: $addingLink) { linkForm }
        .onAppear { if library.snapshot == nil { library.refresh() } }
        .onDisappear { library.close() }
        .alert(pending?.title ?? "Virtual Media", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { action in
            Button("Cancel", role: .cancel) {}
            Button(action.label, role: action.destructive ? .destructive : nil) { library.perform(action) }
        } message: { action in
            Text(action.explanation)
        }
    }

    private var header: some View {
        SheetHeading(
            title: "Virtual Media",
            symbol: "externaldrive.fill",
            size: .compact,
            badgeStyle: AnyShapeStyle(LinearGradient(colors: [.teal, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
        ) {
            Text(library.target).lineLimit(1).truncationMode(.middle)
        } trailing: {
            HStack(spacing: 10) {
                if let state = library.snapshot {
                    let ready = state.canManage || state.mounted
                    let color: Color = state.busy ? .orange : state.mounted ? .blue : ready ? .green : .secondary
                    HStack(spacing: 6) {
                        Circle().fill(color).frame(width: 7, height: 7)
                        Text(state.busy ? "Busy" : state.mounted ? "Mounted" : ready ? "Ready" : "Offline")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(color.opacity(0.11), in: Capsule())
                }
                Button { library.refresh() } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless).disabled(library.working).help("Refresh files and drive status")
                .accessibilityLabel("Refresh drive")
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
    }

    private func browser(_ state: MediaSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 8) {
                HStack {
                    Label(state.label, systemImage: "externaldrive").font(.headline).lineLimit(1)
                    Spacer()
                    if let free = state.free, let total = state.capacity, total > 0 {
                        Text("\(bytes(free)) free of \(bytes(total))").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if let free = state.free, let total = state.capacity, total > 0 {
                    GeometryReader { geo in
                        let used = max(0, total - free)
                        Capsule().fill(.primary.opacity(0.09))
                            .overlay(alignment: .leading) {
                                Capsule().fill(LinearGradient(colors: [.blue, .teal], startPoint: .leading, endPoint: .trailing))
                                    .frame(width: used == 0 ? 0 : max(5, geo.size.width * Double(used) / Double(total)))
                            }
                    }.frame(height: 7).accessibilityHidden(true)
                }
            }
            if library.transferring {
                transfer
            } else {
                uploadArea
            }
            HStack(spacing: 7) {
                Text("Files on drive").font(.headline)
                Text("\(state.files.count)").font(.caption.monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                Spacer()
                if let notice = library.notice {
                    Label(notice, systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                } else if library.working {
                    ProgressView().controlSize(.small)
                }
                if !library.working {
                    Button {
                        link = ""
                        remoteName = ""
                        addingLink = true
                    } label: { Label("Import from URL…", systemImage: "link") }
                    .buttonStyle(.borderless).foregroundStyle(Color.accentColor)
                }
            }
            if state.files.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.system(size: 28, weight: .light)).foregroundStyle(.tertiary)
                    Text("No files yet").font(.headline)
                    Group {
                        #if os(iOS) || os(visionOS)
                        Text("Upload from Files or mount the drive to copy files back from the PC.")
                        #else
                        Text("Upload from your Mac or mount the drive to copy files back from the PC.")
                        #endif
                    }
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(state.files) { file in
                            fileRow(file, state)
                            if file.id != state.files.last?.id { Divider().padding(.leading, 48) }
                        }
                    }
                }
                .background(fileListBackground, in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.09)))
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var fileListBackground: Color {
        #if os(iOS) || os(visionOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    private var linkForm: some View {
        let url = MediaLibrary.directLink(link)
        let suggested = url?.lastPathComponent ?? ""
        let name = remoteName.isEmpty ? suggested : remoteName
        func importFile() {
            guard let url, MediaFile.validName(name), library.canManage else { return }
            library.importLink(url, name: name)
            addingLink = false
        }
        return VStack(alignment: .leading, spacing: 18) {
            SheetHeading(
                title: "Import from URL",
                symbol: "link",
                detail: "Enter a direct HTTPS file link. Overlook downloads it temporarily, then uploads it to the KVM.",
                size: .compact
            )
            TextField("https://example.com/file.iso", text: $link)
                .accessibilityLabel("File URL")
                #if os(iOS) || os(visionOS)
                .focused($linkField, equals: .url)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.next).onSubmit { linkField = .name }
                #endif
            TextField(suggested.isEmpty ? "File name on the drive" : suggested, text: $remoteName)
                .accessibilityLabel("File name on the drive")
                #if os(iOS) || os(visionOS)
                .focused($linkField, equals: .name)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.done).onSubmit(importFile)
                #endif
            PanelFooter {
                Button("Cancel") { addingLink = false }.keyboardShortcut(.cancelAction)
                Button("Import", action: importFile)
                    .keyboardShortcut(.defaultAction)
                    .disabled(url == nil || !MediaFile.validName(name) || !library.canManage)
            }
        }
        .controlSize(.large).textFieldStyle(.roundedBorder)
        .panelForm(width: 432)
        #if os(iOS) || os(visionOS)
        .onAppear { linkField = .url }
        #endif
    }

    private var uploadArea: some View {
        #if os(iOS) || os(visionOS)
        Button { importingFiles = true } label: {
            Label("Upload from Files…", systemImage: "arrow.up.doc")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(!library.canManage)
        #else
        Button(action: chooseFiles) {
            HStack(spacing: 13) {
                Image(systemName: "arrow.up.doc").font(.system(size: 25, weight: .medium)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(dropping ? "Release to upload" : "Drop files here").font(.headline)
                    Text("Add files or a disk image from your Mac.").foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Text("Choose Files…").fontWeight(.medium).foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 12).padding(.vertical, 6).background(Color.accentColor.opacity(0.11), in: Capsule())
            }
            .padding(.horizontal, 18)
            .frame(height: 82)
            .background(Color.accentColor.opacity(dropping ? 0.13 : 0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(dropping ? 1 : 0.45),
                                                                   style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Choose files to upload")
        .disabled(!library.canManage)
        .dropDestination(for: URL.self) { urls, _ in
            guard library.canManage, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            library.upload(urls)
            return true
        } isTargeted: { dropping = $0 }
        #endif
    }

    private var transfer: some View {
        VStack(spacing: 10) {
            HStack {
                Text(library.activity ?? "Transferring…").font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let progress = library.fraction {
                    Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
                Button("Cancel") { library.cancel() }.controlSize(.small)
            }
            ProgressView(value: library.fraction).progressViewStyle(.linear)
        }
        .padding(.horizontal, 16).frame(height: 82)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }

    private func fileRow(_ file: MediaFile, _ state: MediaSnapshot) -> some View {
        HStack(spacing: 10) {
            Image(systemName: file.isImage ? "opticaldisc" : "doc.fill")
                .foregroundStyle(file.isImage ? Color.indigo : .blue)
                .font(.system(size: 19)).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(1).truncationMode(.middle).help(file.name)
                Text(file.complete ? bytes(file.size) : "Incomplete upload")
                    .font(.caption).foregroundStyle(file.complete ? Color.secondary : .orange)
            }
            Spacer(minLength: 4)
            if file.isImage {
                Button("Mount Image…") { pending = .mountDisc(file) }
                    .controlSize(.small).disabled(!MediaAction.mountDisc(file).allowed(on: state))
            }
            Button { download(file) } label: {
                Image(systemName: "arrow.down.to.line").frame(width: 24, height: 26)
            }
            .buttonStyle(.borderless).disabled(!file.complete || !MediaFile.validName(file.name))
            #if os(iOS) || os(visionOS)
            .help("Save to Files")
            #else
            .help("Download to your Mac")
            #endif
            .accessibilityLabel("Download \(file.name)")
            Button { pending = .remove(file) } label: {
                Image(systemName: "trash").frame(width: 24, height: 26)
            }
            .buttonStyle(.borderless).disabled(!MediaAction.remove(file).allowed(on: state))
            .help("Delete from drive…").accessibilityLabel("Delete \(file.name) from drive")
        }
        .disabled(!library.canManage)
        .padding(.horizontal, 12)
        #if os(iOS) || os(visionOS)
        .frame(minHeight: 48)
        #else
        .frame(height: 48)
        #endif
    }

    private func mounted(_ state: MediaSnapshot) -> some View {
        VStack(spacing: 14) {
            Image(systemName: state.usb == true ? "externaldrive.connected.to.line.below.fill" : "opticaldisc.fill")
                .font(.system(size: 40)).foregroundStyle(Color.accentColor)
                .frame(width: 86, height: 86).background(Color.accentColor.opacity(0.10), in: Circle())
            Text(state.usb == true ? "USB drive shared with the PC" : "Disk image mounted")
                .font(.title2.weight(.semibold)).foregroundStyle(.primary)
            if state.usb == true {
                Text("Open \(state.label) on the remote PC to read or copy files. Eject the drive on the PC before you stop sharing.")
                    .foregroundStyle(.secondary).frame(maxWidth: 380)
                Button("Stop Sharing…") { pending = .ejectUSB }.buttonStyle(.borderedProminent)
                    .disabled(library.working || !state.canEject)
            }
            if state.disc == true {
                Text(state.image ?? "Virtual CD/DVD").lineLimit(1).truncationMode(.middle).frame(maxWidth: 400)
                Button("Eject Image…") { pending = .ejectDisc }.disabled(library.working || !state.canEject)
            }
            if library.working { ProgressView().controlSize(.small) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func placeholder(_ title: String, _ detail: String, _ symbol: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 32)).foregroundStyle(.secondary)
            Text(title).font(.title2.weight(.semibold))
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 390)
            Button("Refresh") { library.refresh() }.disabled(library.working)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        PanelFooter(showsDivider: false) {
            if let state = library.snapshot, state.canManage {
                Text(state.usb == nil ? "Enable USB Storage in the GL.iNet console for file sharing."
                     : "USB sharing lets the remote PC read and change every file on this drive.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if library.snapshot?.mounted == true {
                Text("Closing this panel leaves the media mounted.").font(.callout).foregroundStyle(.secondary)
            }
        } actions: {
            Button("Done") { dismiss() }.disabled(library.working).keyboardShortcut(.cancelAction)
            if let state = library.snapshot, state.canManage {
                Button("Mount USB Drive…") { pending = .mountUSB }
                    .buttonStyle(.borderedProminent).disabled(library.working || !state.canMountUSB)
            }
        }
        .controlSize(.large).padding(.horizontal, 22)
        #if os(iOS) || os(visionOS)
        .padding(.vertical, 12)
        #else
        .frame(height: 68)
        #endif
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }

    #if os(macOS)
    private func chooseFiles() {
        let picker = NSOpenPanel()
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        picker.prompt = "Upload"
        picker.begin { if $0 == .OK { library.upload(picker.urls) } }
    }

    private func download(_ file: MediaFile) {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.prompt = "Save Here"
        picker.message = "Choose a folder for “\(file.name)”."
        picker.begin { if $0 == .OK, let url = picker.url { library.download(file, to: url) } }
    }
    #elseif os(iOS) || os(visionOS)
    private func download(_ file: MediaFile) {
        guard export == nil else { return }
        library.prepareExport(file) { staged in
            export = staged
            exportingFile = true
        }
    }
    #endif
}

#if os(iOS) || os(visionOS)
extension MediaStagedFile: @retroactive Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { SentTransferredFile($0.url) }
    }
}
#endif

private extension MediaAction {
    var destructive: Bool { if case .remove = self { return true }; return false }
    var title: String {
        switch self {
        case .mountUSB: "Share the entire USB drive?"
        case .mountDisc: "Mount this disk image?"
        case .ejectUSB: "Did you eject the drive on the PC?"
        case .ejectDisc: "Eject the disk image?"
        case .remove: "Delete this file from the KVM?"
        }
    }
    var label: String {
        switch self {
        case .mountUSB: "Mount USB Drive"
        case .mountDisc: "Mount Image"
        case .ejectUSB: "Stop Sharing"
        case .ejectDisc: "Eject Image"
        case .remove: "Delete File"
        }
    }
    var explanation: String {
        switch self {
        case .mountUSB: "The PC can read, change and delete all files on this drive. Stop sharing to manage files in Overlook."
        case .mountDisc(let file): "The PC will see “\(file.name)” as a read-only CD/DVD. Other files stay on the KVM."
        case .ejectUSB: "Wait for copies to finish and safely eject the drive on the remote PC first to avoid losing data."
        case .ejectDisc: "Make sure the remote PC is finished using this image before ejecting it."
        case .remove(let file): "“\(file.name)” will be permanently removed from the KVM. This cannot be undone."
        }
    }
}
