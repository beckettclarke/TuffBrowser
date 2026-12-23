import Foundation

// There's no iCloud off Apple's devices (Sources/Tuff/Host/NoCloud.swift); only its notification's name is mentioned.
extension Notification.Name {
    public static let CKAccountChanged = Notification.Name("CKAccountChanged")
}
