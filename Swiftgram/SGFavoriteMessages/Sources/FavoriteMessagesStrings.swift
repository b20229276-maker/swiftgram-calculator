import Foundation

/// User-visible strings for the Favourite Messages UI.
///
/// These are plain constants, NOT `PresentationStrings` entries: the
/// patch proposals wire them into `PresentationStrings` (new keys, see
/// `w13-report.md`) at integration time, when the Mac/Xcode side can
/// regenerate the strings table. Keeping them here means the store and
/// the patch proposals can be reviewed without touching the generated
/// strings file from this Linux VM. At integration, move each string
/// into `PresentationStrings` under the `SGFavoriteMessages_` prefix and
/// delete this enum's use at the call site (keep the enum as the
/// fallback/source of truth until then).
///
/// Android originals (APK_FEATURE_INVENTORY.md §3.4): `Favorite messages`
/// (ARSC `0x7f102510`), `Enable Favorite Messages` (ARSC `0x7f100f16`).
public enum FavoriteMessagesStrings {
    public static let screenTitle = "Favorite Messages"
    public static let enableFavoriteMessages = "Enable Favorite Messages"
    public static let allMessages = "All Messages"
    public static let uncategorisedMessages = "Uncategorized Messages"
    public static let categoriesSection = "Categories"
    public static let newCategory = "New Category"
    public static let editCategoryName = "Edit Category Name"
    public static let deleteCategory = "Delete Category"
    public static let addToCategory = "Add to Category"
    public static let removeFromCategory = "Remove from Category"
    public static let noFavoriteMessages = "No favorite messages yet"
    public static let noCategories = "No categories yet"
    public static let categoryNamePlaceholder = "Category name"
    public static let deleteCategoryConfirmation = "Deleting this category will remove it from all messages in it. The messages themselves will not be deleted."
}
