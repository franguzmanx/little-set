import Foundation

extension Engine {
    /// Decode off the frame queue. It keeps presenting the current room until the replacement is ready.
    /// Complete on the frame queue so the new room and its camera state change between frames.
    func switchRoom(to directory: URL, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard !self.roomLoading else { completion(false); return }
            if self.stage?.directory == directory.path { completion(true); return }
            self.roomLoading = true
            self.roomLoadQueue.async {
                let replacement = autoreleasepool { Stage(dir: directory.path) }
                self.queue.async {
                    self.roomLoading = false
                    guard let replacement else { completion(false); return }
                    if let current = self.stage {
                        replacement.keepCameraState(from: current)
                        current.sx.recipeFileWatch?.cancel()
                        current.sx.recipeDirectoryWatch?.cancel()
                    } else {
                        replacement.roomExposure.reset(trimEV: RoomBrightnessPreference.read(cameraID: self.cameraID))
                    }
                    let pitch = self.camOnLid && self.lidHeld != 0 ? CGFloat(self.lidHeld - 90) : 0
                    replacement.tilt = min(max(pitch, replacement.tiltRange.lowerBound), replacement.tiltRange.upperBound)
                    replacement.tiltNow = self.camOnLid && self.lidHeld != 0 ? replacement.roomPitch(pitch) : replacement.tilt
                    replacement.watchRecipes(in: replacement.directory, queue: self.queue)
                    self.stage = replacement
                    logLine("room: switched to \(directory.lastPathComponent)")
                    completion(true)
                }
            }
        }
    }
}
