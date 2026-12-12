# Screen Search

Screen Search lets you select something on screen and search for it without
leaving what you are doing. Circle it, scribble over it, tap a line of text or
drag a rectangle around it, then search its text or its image. Results open in
a results panel inside the app instead of your default browser.

It is optional. Install it from **Settings › Features › Tools › Screen
Search**; uninstalling it there removes its shortcut, closes its windows and
forgets its browsing session.

## Using it

1. Press the shortcut, **⌃⌥⌘F** by default, or click **Search the Screen** in
   **Settings › Quick tools › Screen Search**. The first time, Vorssaint
   explains why it needs Screen Recording before macOS asks.
2. The screen under the pointer freezes and dims. Then:
   - **Circle or scribble** over what you want. The selection is the
     rectangle around your stroke.
   - **Tap** a line of text to select that line.
   - **Drag a rectangle** with Shift held, or switch the toolbar to
     **Rectangle**.
3. Adjust the selection by dragging its grips or dragging it. You can also
   use the arrow keys to move it (Shift for steps of 10) and Option with the
   arrow keys to resize it. ⌘A selects the whole screen. Draw again to start
   over.
4. Text in the selection is recognized on your Mac and previewed under it.
   Choose **Search Text** or **Search Image**. Return picks Search Text when
   text was found and Search Image otherwise. **Esc** or **Cancel** closes the
   overlay without doing anything.
5. The results panel shows the provider's page with back, forward, reload or
   stop, an editable query, a Text/Image switch, the provider menu, **Open in
   Browser** and close. ⌘[ and ⌘] go back and forward, ⌘R reloads, ⌘L edits
   the query and ⌘W closes. Closing the panel returns you to the app you were
   using.

## How it works without API keys

- **Capture:** one still of the display under the pointer, taken with
  ScreenCaptureKit through the same engine as screenshots. It is kept in
  memory only and discarded when the overlay or panel closes. Nothing is
  saved.
- **Text:** recognized offline with Apple's Vision framework, the same
  recognition **Copy text from screen** uses. Recognized line breaks become
  spaces, and very long text is shortened at a word boundary.
- **Text search:** the panel loads the ordinary public results page of Google,
  Bing or DuckDuckGo with the text in the address, as if you had typed it into
  the provider's own search box. Nothing is read back from the page.
- **Image search:** no supported public page accepts an image in its address,
  and Vorssaint does not post images to private upload endpoints. Instead the
  panel opens the provider's own image search page, **Google Images** (its
  Search by image / Google Lens button) or **TinEye**. When you use that
  page's upload control, Vorssaint shows a confirmation naming the receiving
  site with a preview of your selection. Choose **Upload Selection**, **Choose
  Another File…** or **Cancel**. Only Upload Selection sends the selection.
  **Copy Image** puts the selection on the clipboard for pages that accept a
  paste.

## Privacy

- The capture, the selection and recognized text never leave your Mac unless
  you confirm an upload, or you choose Search Text, which sends the text to
  the text provider.
- A confirmed upload uses an owner-only temporary file. It is deleted when the
  panel closes, when the feature is switched off or uninstalled, and at the
  next launch if the app ended without closing the panel.
- Pages use a website data store that lives only in memory for the app
  session. Cookies and history are never written to disk, and the store is
  dropped when the feature is turned off.
- Links to other apps (mail, phone, app stores) open only when you click them.
  `file:` and script addresses are refused, and the panel never downloads
  files.

See [Privacy](PRIVACY.md) and [Permissions](PERMISSIONS.md) for the full
picture.

## Limitations

- **The selection is a rectangle.** A circle or scribble selects the rectangle
  around it, and a tap selects a recognized line of text. Screen Search does
  not detect objects. A tap away from text selects nothing and says so.
- **Image search needs one step on the provider's page.** You start the upload
  with that page's own control. Vorssaint then offers your selection after
  asking. Providers change their pages; if a provider stops offering an
  upload control, use Copy Image and paste, or Open in Browser.
- **Bing Visual Search is not offered.** During development its page
  redirected to a marketing page in some regions instead of an upload page.
- **Providers' own features are theirs.** A results page may show a
  provider's own summaries or AI features. Screen Search adds none and makes
  no claims about them.
- **One display at a time.** The overlay covers the display under the pointer.
- **First recognition can be slow.** The first time Vision runs after an
  install or update, macOS may take several seconds to prepare its models.
  Search Image stays available meanwhile.
