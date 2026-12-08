// main.swift
// OpenSuperMLX

import Foundation

if OpenSuperMLXCLI.handles(Array(CommandLine.arguments.dropFirst())) {
    OpenSuperMLXCLI.main()
} else {
    OpenSuperMLXApp.main()
}
