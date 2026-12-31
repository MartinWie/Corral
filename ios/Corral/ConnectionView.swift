import CorralWire
import SwiftUI

/// How a machine is reached: its addresses in the order they are tried, and the user's own ones.
struct ConnectionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let remote: Remote
    @State private var editing: Edit?
    @State private var text = ""
    @State private var problem: String?

    /// `address` nil: a new one.
    private struct Edit: Equatable { var address: String? }

    var body: some View {
        let own = remote.machine.own, given = remote.machine.given, isMac = remote.machine.info.isMac
        NavigationStack {
            List {
                Section {
                    ForEach(Array(own.enumerated()), id: \.element) { i, address in
                        Button { edit(address) } label: { AddressRow(remote: remote, address: address, place: i + 1) }
                            .buttonStyle(.plain)
                            .accessibilityHint("Edits it")
                    }
                    .onDelete { at in change { $0.remove(atOffsets: at) } }
                    .onMove { from, to in change { $0.move(fromOffsets: from, toOffset: to) } }
                    Button("Add Address", systemImage: "plus") { edit(nil) }
                        .disabled(own.count >= Machine.maxOwn)
                } header: {
                    Text("Your addresses")
                } footer: {
                    Text("Tried first, from top to bottom. Only on this iPhone.")
                }
                Section {
                    ForEach(Array(given.enumerated()), id: \.element) { i, address in
                        AddressRow(remote: remote, address: address, place: own.count + i + 1)
                            .swipeActions {
                                if own.count < Machine.maxOwn {
                                    Button("Try First") { change { $0.insert(address, at: 0) } }.tint(.accentColor)
                                }
                            }
                    }
                } header: {
                    Text("From your Mac")
                } footer: {
                    Text((own.isEmpty ? "Tried from top to bottom. " : "Tried next. ") + (isMac
                         ? "Your Mac keeps this list up to date. It lets this iPhone in over Tailscale, and over the local network if you allow that there in Settings › Mobile."
                         : "Your Mac keeps this list up to date. Where iPhones may connect from is set there in Settings › Servers."))
                }
                Section {
                    Button("Reconnect Now", systemImage: "arrow.clockwise") { model.reconnect(remote) }
                        .disabled(remote.state == .connecting)
                } footer: {
                    if case .failed(let why) = remote.state { Text(why) }
                }
            }
            .navigationTitle(remote.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !own.isEmpty { ToolbarItem(placement: .topBarLeading) { EditButton() } }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .alert(editing?.address == nil ? "Add Address" : "Change Address", isPresented: Binding { editing != nil } set: { if !$0 { editing = nil } }) {
                TextField("Hostname or IP address", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Cancel", role: .cancel) {}
                Button("Save", action: save)
            } message: {
                Text("It must lead to \(remote.name): the host key is checked as always.")
            }
            .alert("Not saved", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {
                Button("OK") {}
            } message: {
                Text(problem ?? "")
            }
        }
    }

    private func edit(_ address: String?) {
        text = address ?? ""
        editing = Edit(address: address)
    }

    private func save() {
        guard let editing else { return }
        guard let new = Machine.address(text) else {
            problem = "Enter only a hostname or an IP address, without a user or port."
            return
        }
        guard new != editing.address?.lowercased() else { return }
        guard !remote.machine.own.contains(where: { $0.lowercased() == new }) else {
            problem = "\(new) is already in your list."
            return
        }
        change { own in
            if let i = editing.address.flatMap(own.firstIndex) { own[i] = new } else { own.append(new) }
        }
    }

    private func change(_ body: (inout [String]) -> Void) {
        var own = remote.machine.own
        body(&own)
        withAnimation { model.setAddresses(own, of: remote) }
    }
}

private struct AddressRow: View {
    let remote: Remote
    let address: String
    let place: Int

    var body: some View {
        HStack(spacing: 12) {
            Text("\(place)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(address).lineLimit(1).truncationMode(.middle)
                Text(kind).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            result
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var kind: String {
        switch AddressKind(address) {
        case .tailscale: "Tailscale"
        case .localName: "Name on the local network"
        case .localNetwork: "Local network"
        case .other: "Other address"
        }
    }

    @ViewBuilder private var result: some View {
        switch remote.tries[address] {
        case .trying where remote.state == .connecting:
            ProgressView()
        case .connected where remote.state == .ready:
            Label("In use", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
        case .failed(let why):
            Text(why).font(.caption).foregroundStyle(.orange)
        default:
            EmptyView()
        }
    }
}
