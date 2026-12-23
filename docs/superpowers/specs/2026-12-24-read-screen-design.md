# Reading a guest's screen as text

**Why:** an agent that drives a VM gets only pictures. They cost much more than text, small text gets lost when they are scaled
down, and it has to guess where to click. Models without vision can't use them at all.

## Decided

- A read-only MCP tool, `read_screen`, and `vitrinectl read-screen`: the text on the screen, line by line, with the point to click.
- macOS's own text recognition (Vision), on the full-size screenshot. Nothing is downloaded, nothing leaves the Mac, and nothing has to run
  in the guest, so it also works at boot menus, installers and login screens, for every guest.
- `find` returns only the places of a text, the middle of the text itself and not of its line. Upper and lower case, accents, full-width
  forms, spaces, and characters that recognition confuses (l and 1, O and 0) don't matter.
- The points are the ones `click` takes: pixels of the last screenshot. Reading doesn't change that scale. Without an earlier
  screenshot it sets the one a default screenshot would have. The command line uses display pixels, as `vitrinectl click` does.
- It says that recognition can misread, and to take a screenshot when it matters. It sees no icons.

## Approaches

1. **Recognition on the Mac (chosen).** Every guest, any state, no change in the guest.
2. Accessibility trees (AT-SPI, UI Automation): exact and with the kind of each control, but separate work for each system, only after login,
   and many programs offer nothing. May follow as a second source for the same tool.
3. Text in the result of `screenshot`: the picture would still be sent.

## Checked against the design

- A screen of text can be long: at most 400 lines are returned, and the result says how many were left out.
- Text on a guest's screen is data from the guest, like the output of `exec`; the tool's description says so.
- Languages: Vision detects them. On drawn pages that was as good as naming them, for Chinese and Japanese, and better for English. Its
  language correction stays off, as it is made for prose and a screen has commands, paths and names.
- Vision shrinks a large image first, and 13-pixel text on a 2560×1600 screen came out as noise. So the screen is read in overlapping parts
  of 1000×600 and the lines are put together again, 2 to 3 s for a Retina display. Whole-width strips were unreliable. Parts of
  1400×840 are faster but had more bad lines (309 of 1,800, against 253). Now and then Vision takes two rows for one line; that
  nonsense is dropped when the rows were also read one by one. A word longer than the overlap (a path, a hash) is cut in
  both parts and is put together from its two ends by the characters they share.
- For some cuts Vision finds nothing in a part full of text, each time again. The whole screen is read once more (0.2 to 0.8 s), only to
  fill such gaps: on a large screen that look gives nonsense for small text, so it never touches what the parts have read.
- The first use of a new build takes one to two minutes, while macOS prepares the model, so the MCP server starts with that; after that it loads in a fraction of a second.

## Steps

1. `ScreenText` (recognize, order, find, format) with tests on drawn images; the tool and the command.
2. Docs in four languages. A real guest: text console, Xfce, Chinese, click on what was found.
