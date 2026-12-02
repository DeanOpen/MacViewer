/// The owner's fixed choices: these are not settings and have no toggles.
enum PersonalPrivacy {
    /// UltraViewer passwords change on restart; never keep or auto-fill them.
    static let savesPasswords = false
    static let showsRemoteCursor = false
    /// Hidden whenever control is on, which also lightens the remote image.
    static let showsRemoteWallpaper = false
}
