// NotificationName+App.swift
// OpenSuperMLX

import Foundation

extension Notification.Name {
    static let appPreferencesLanguageChanged = Notification.Name("AppPreferencesLanguageChanged")
    static let indicatorWindowDidHide = Notification.Name("IndicatorWindowDidHide")
    static let microphoneDisconnected = Notification.Name("microphoneDisconnected")
    static let outputDeviceDidChange = Notification.Name("outputDeviceDidChange")
    static let outputDeviceClassificationDidChange = Notification.Name("outputDeviceClassificationDidChange")
    static let saveReservationReleased = Notification.Name("saveReservationReleased")
    static let promptPresetsDidChange = Notification.Name("promptPresetsDidChange")
    static let dictationCleanupDidChange = Notification.Name("dictationCleanupDidChange")
}
