# SimPleview Help

## Opening files and managing tabs

**Open or create.** Press `⌘O` to open a PDF or image, or drag a file in from Finder. Use File → Open Recent to reopen a document. File → New Blank File lets you choose a size and a location. Set the defaults in Settings → Files.

**Tabs and groups.** Documents normally open as tabs. If you reopen an open PDF, you can go to its tab or open another copy in a tab. Reading Tools → Window Management organizes groups. General settings also let you control the confirmation for closing the last tab in a group.

**View the file elsewhere.** The Finder button reveals the file. The browser button opens it in the browser chosen in General settings.

## Reading, search, and navigation

**Go to a page.** Type a page number in the toolbar and press Return, or use the thumbnails or outline on the left. The back button returns to your previous position. The View menu controls zoom, actual size, fit page, and the sidebars.

**Find text.** Press `⌘F`, type in the right sidebar, and press Return. Click a match to jump to it. With focus in the results list, use the arrow keys to move through matches. General settings let you start at the current page or the start of the document. Scans need a searchable text layer for text search.

**Follow internal links.** Hover to preview the destination or click to jump. Use the toolbar’s back button to return.

## Pages and printing

**Select pages.** In the thumbnail sidebar, hold `⌘` to select separate pages or `Shift` to select a range. With thumbnails focused, `⌘A` selects every page. Rotation applies to all selected pages.

**Reorder, copy, and insert.** Drag thumbnails to reorder pages. Right-click for copy, paste, rotate, delete, or insertion of blank pages, PDFs, or images such as JPG and PNG. You can also drag a PDF or image to the desired position in the sidebar. Settings → Files controls the default blank-page size.

**Print.** Use File → Print or `⌘P` to open the system print dialog. It provides printer, page-range, scaling, and PDF output options.

## Text annotations and colors

**Annotate text.** Choose Highlight, Underline, or Strikeout and drag over text. Use the selection tool for normal text selection and copying. The Annotations sidebar lists notes and takes you to their pages. Use a selected annotation’s menu to add text, change color, or delete it. Undo and Redo are in Edit.

**Colors.** The toolbar palette controls the color in use. Add a swatch with the plus button, drag to reorder swatches, or hover for about two seconds to remove one. Settings → Reading controls default colors and widths and the idle delay before returning to selection. Use the eye button to show or hide annotations.

## Drawing and signatures

**Draw.** Click Draw to activate the pen and click it again to set the width of future strokes. Leave drawing mode to select ink, then drag it or resize using its handles. The saved PDF uses vector ink, which stays sharp when zoomed in.

**Sign.** Open the Signature menu and import a signature image. Click its thumbnail to place it in the visible area of the page, then select and drag to adjust it. The signature library stays on this Mac. To fix a signature to the page, export a flattened copy.

**Signature location.** The default folder is `~/Documents/SimPleview/signature`. To see or change it, open Settings → Files → Signatures. The toolbar reads the selected folder and saves new imports there. Existing images stay in their original folder. If macOS blocks access, choose Authorize Signature Folder in the toolbar’s Signature menu and select that folder.

## Forms and text boxes

**Fill forms.** Choose Form Filling from Form and Text Tools, then click a field and type. The app displays existing form fields and attempts to detect printed blanks. Leave the field or save to commit the change.

**Insert text.** In the same menu, set the font, size, color, bold, or italic, then choose Insert Text Box and click the page. Press `Esc` to cancel placement. When selected, the box shows a border and can be moved, edited, or deleted. Use a text box for a blank the app did not detect.

## Saving, exporting, and syncing

**Save the original.** PDFs save automatically after a pause in editing. Press `⌘S` to save manually. If the status bar reports pending or failed changes, click its save status to retry. If the file has changed elsewhere, keep the current edits or export a copy before deciding whether to replace the original.

**Export.** File → Export PDF lets you choose a destination and whether to flatten. Keep annotations editable for further work, or flatten them into the page appearance for distribution or printing. Set export defaults, image size, and JPEG quality in Settings → Files.

**Sync.** Open the same iCloud Drive file on both devices and let the system finish syncing before switching. When SimPleview reports a successful save, the local write is complete. The system handles synchronization. If edits from different devices conflict, choose which version to keep.

## Comparison, eye care, and slides

**Compare.** The Comparison toolbar button opens a separate view of the current PDF. Navigate to different pages in the two windows to compare them.

**Eye care.** Use the Background Color button to cycle the tints displayed in the reading window.

**Present.** Use the slideshow button to start, arrow keys to turn pages, and `Esc` to leave. Right-click the toolbar to customize its buttons and their order.

**Slideshow pointer.** Option-click the slideshow button or use View → Slideshow Pointer to choose a red, green, or orange dot, a crosshair, or a baton. Press `P` during the slideshow to show or hide it temporarily. The pointer is drawn in the presentation window and can appear when that window is shared.

## Reading records, tasks, and focus

**Reading records.** Enable reading records in General settings to use Record in the right sidebar. Reading Tools → History opens reading history and statistics. Settings → Reading controls the storage location and charts. Open the global author library from Reading Tools.

**Tasks and calendars.** The Todo sidebar shows reminders and calendar events. Grant system access before adding tasks or events. Filter by the current document or double-click the time grid to choose the start of a new event.

**Focus timer.** Open Pomodoro from the toolbar, enter the number of minutes, and start. The countdown appears in the menu bar. Return within five minutes to resume. An absence of five minutes or more ends the session. With Calendar access, the app records completed sessions at their actual times. If the Pomodoro module is enabled, reading sessions of at least an hour are also recorded when you read without a running timer.

## AI chat and PDF reading

**Configure and switch.** In Settings → AI, add a Chat Completions-compatible API with its base URL, key, and exact model ID from the provider. Add multiple APIs if needed, and choose a model in chat. Enable vision only for models that accept images.

**Ask or pause.** Open the AI panel and type a question. Responses appear in order and can be paused. Read Current Page and Read Entire PDF send images of the selected pages to the chosen service. Whole-document reading runs in batches. Vision models can also read scans.

**Global memory.** Open the local `GlobalMemory.md` file from AI settings to set long-term chat preferences. Its contents are included in requests to the selected model.

## Settings, shortcuts, and troubleshooting

**Customize.** General settings cover language, window management, eye care, Pomodoro, AI, Todo, reading records, search starting point, memory mode, and automatic updates. Settings → Shortcuts lists command keys by category and lets you change them. The keys in this guide are the defaults.

**Check for updates.** Use SimPleview → Check for Updates to check published GitHub releases. The automatic-check option is in General settings. Manual checks remain available when that option is off.

**Recover after an interruption.** If a crash report is available at the next launch, copy it or reveal it in Finder. If a file has moved or has not downloaded from iCloud, locate the original in Finder and open it again. Export a copy first if you need to preserve changes when resolving a conflict.
