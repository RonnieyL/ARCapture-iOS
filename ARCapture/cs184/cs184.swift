//
//  cs184.swift
//  cs184
//
//  Created by Erica on 12/4/26.
//

import Foundation
import LockedCameraCapture
import SwiftUI

@main
struct cs184: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in
            cs184ViewFinder(session: session)
        }
    }
}
