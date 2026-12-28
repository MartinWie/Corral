/// What a client of the server may do.
public enum ClientReach: String, Sendable {
    case everything
    /// Watch sessions and answer their prompts.
    case watching
    /// The chats shared with an iPhone, through Corral on the Mac.
    case chats
}
