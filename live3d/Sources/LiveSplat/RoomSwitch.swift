import Foundation

extension Engine {
    /// Decode off the frame queue. It keeps presenting the current room until the replacement is ready.
    /// Complete on the frame queue so the new room and its camera state change between frames.
    /// willSwap: called on the main queue once the new room is decoded, `swapDelay` seconds before it replaces the old one, so the
    /// window can start its focus pull (RoomsUI.swift) and the cut lands under the blur. Not called when the room is already shown.
    func switchRoom(to directory: URL, swapDelay: TimeInterval = 0, willSwap: (() -> Void)? = nil, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard !self.roomLoading else { completion(false); return }
            if self.stage?.directory == directory.path { completion(true); return }
            self.roomLoading = true
            self.roomLoadQueue.async {
                let replacement = autoreleasepool { Stage(dir: directory.path) }
                self.queue.async {
                    guard let replacement else { self.roomLoading = false; completion(false); return }
                    if let current = self.stage { replacement.keepCameraState(from: current, orientation: self.roomOrientation) }
                    let pitch = self.camOnLid && self.lidHeld != 0 ? CGFloat(self.lidHeld - 90) : 0
                    replacement.tilt = min(max(pitch, replacement.tiltRange.lowerBound), replacement.tiltRange.upperBound)
                    replacement.tiltNow = self.camOnLid && self.lidHeld != 0 ? replacement.roomPitch(pitch) : replacement.tilt
                    let cameraID = self.cameraID
                    replacement.prepareRoomReference(on: self.queue) {
                        if let willSwap { DispatchQueue.main.async(execute: willSwap) }
                        self.queue.asyncAfter(deadline: .now() + max(0, swapDelay)) {
                            self.roomLoading = false
                            if let current = self.stage {
                                // Camera measurements can advance while the plate is being read.
                                replacement.keepCameraState(from: current, orientation: self.roomOrientation)
                                replacement.applyRoomReference(sameCamera: cameraID == self.cameraID)
                                current.sx.recipeFileWatch?.cancel()
                                current.sx.recipeDirectoryWatch?.cancel()
                                current.releaseIdleMemory()
                            } else {
                                replacement.roomExposure.reset(trimEV: RoomBrightnessPreference.read(cameraID: self.cameraID))
                            }
                            replacement.watchRecipes(in: replacement.directory, queue: self.queue)
                            self.stage = replacement
                            self.flushRoomSwitchCaches()
                            logLine("room: switched to \(directory.lastPathComponent)")
                            completion(true)
                        }
                    }
                }
            }
        }
    }
}
