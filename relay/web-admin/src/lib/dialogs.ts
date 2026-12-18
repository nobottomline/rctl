/**
 * An open dialog that holds the page: anything with a dialog role but the
 * offers that sit beside it (marked `data-nonmodal`), and anything that
 * holds the page without being a dialog at all (marked `data-page-held`).
 * Page shortcuts check it so a key never acts behind a dialog.
 */
export const OPEN_MODAL =
  '[role="dialog"]:not([data-nonmodal]), [role="alertdialog"], [data-page-held]'

/** Whether a dialog that holds the page is open now. */
export const modalOpen = () => document.querySelector(OPEN_MODAL) !== null
