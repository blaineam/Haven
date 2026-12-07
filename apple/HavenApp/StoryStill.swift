import CoreGraphics

/// Whether a still from the photo output can be used as the story photo.
enum StoryStill {
    /// The story camera is locked to portrait, and the viewfinder orients its own frames. The photo
    /// output is oriented separately, by its capture connection and the camera hardware, and on an
    /// iPhone 17 Pro Max a photo was reported arriving turned a quarter turn: the story then filled
    /// itself with the middle of a sideways picture. A still whose shape disagrees with the
    /// viewfinder's is that case, and the viewfinder's own frame is used instead.
    static func matchesViewfinder(photo: CGSize, viewfinder: CGSize) -> Bool {
        guard viewfinder.width > 0, viewfinder.height > 0 else { return true }   // nothing to compare with
        return (photo.width > photo.height) == (viewfinder.width > viewfinder.height)
    }
}
