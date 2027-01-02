import CorralCore
import Foundation

/// The states the sidebar can be narrowed to, as the iPhone's list (`SessionFilter`). Each row is in one.
enum ListState: String, CaseIterable {
    case needsYou, working, done, error, idle

    /// Done only until looked at, as the row shows it.
    init(_ s: LiveStatus?) {
        self = switch s?.activity {
        case .needsInput: .needsYou
        case .working: .working
        case .done where s?.unread == true: .done
        case .error: .error
        default: .idle
        }
    }

    var title: String {
        switch self {
        case .needsYou: "Needs You"
        case .working: "Working"
        case .done: "Done"
        case .error: "Error"
        case .idle: "Idle"
        }
    }
}

/// The narrowed sidebar: what needs the user first, whatever is chosen, then the chosen states.
struct StateList: Equatable {
    typealias Row = SidebarNode.Kind
    enum Section: Hashable {
        /// What is on screen and in none of the others: its row must not be missing.
        case shown
        case state(ListState)
    }
    struct Group: Equatable {
        let section: Section
        let rows: [Row]
    }
    let groups: [Group]

    /// `before`: the list so far. What is on screen stays where it is when its state changes, so that a finished session
    /// doesn't go as it is clicked.
    init(_ rows: [(kind: Row, state: ListState)], chosen: Set<ListState>, shown: Row?, before: StateList?) {
        var by: [Section: [Row]] = [:]
        for r in rows {
            var section = Section.state(r.state)
            let was = r.kind == shown ? before?.groups.first { $0.rows.contains(r.kind) }?.section : nil
            if r.state == .idle, was == .state(.done), chosen.contains(.done) {
                section = .state(.done)
            } else if r.state != .needsYou, !chosen.contains(r.state) {
                guard r.kind == shown else { continue }
                section = was ?? .shown
                if case .state(let s) = section, !chosen.contains(s) { section = .shown }
            }
            by[section, default: []].append(r.kind)
        }
        groups = ([.shown] + ListState.allCases.map(Section.state)).compactMap { s in
            // A chosen state says that there is nothing.
            if case .state(let state) = s, chosen.contains(state) { return Group(section: s, rows: by[s] ?? []) }
            return by[s].map { Group(section: s, rows: $0) }
        }
    }

    var sessions: [UUID] {
        groups.flatMap(\.rows).compactMap { if case .session(let id) = $0 { id } else { nil } }
    }
}

extension SessionManager {
    typealias ListedRow = (kind: SidebarNode.Kind, state: ListState)

    /// Every row the sidebar has for something open, with its state.
    var listedRows: [ListedRow] {
        let rooms = (bots.bots.map(\.id) + bots.channels.map(\.id)).map { id -> ListedRow in
            let state: ListState = switch bots.activity(id) {
            case .needsInput: .needsYou
            case .working, .background: .working
            case .idle: bots.unread(id) > 0 ? .done : .idle
            }
            return (.room(id), state)
        }
        return rooms + workspace.listedSessionsInOrder.map { (.session($0), ListState(live[$0]?.status)) }
            + unattachedBackground.map { job in
                let state: ListState = switch job.activity {
                case .needsInput: .needsYou
                case .working: .working
                case .error: .error
                default: .idle
                }
                return (.background(job.id), state)
            }
    }

    /// The row of what the card shows. A bot's chat and its terminal are one.
    var shownRow: SidebarNode.Kind? {
        guard let id = workspace.selected else { return bots.shown.map { .room($0.place.room) } }
        return bots.seat(session: id).map { .room($0.place.room) } ?? .session(id)
    }

    /// None chosen shows all.
    var shownStates: Set<ListState> { Set(workspace.settings.shownStates.compactMap(ListState.init)) }

    /// `rows` as they should be listed now; nil: nothing chosen, so folders and devices.
    func currentStateList(_ rows: [ListedRow]) -> StateList? {
        let chosen = shownStates
        return chosen.isEmpty ? nil : StateList(rows, chosen: chosen, shown: shownRow, before: stateList)
    }
}
