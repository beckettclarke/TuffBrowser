#!/usr/bin/env python3
"""Writes src/chrome/icons.svg with the shapes of the icons the Windows app shows, by the SF Symbol names the other apps use.

They are Microsoft's Fluent System Icons (MIT licence, https://github.com/microsoft/fluentui-system-icons): Apple's symbols may
only be used on Apple's systems. Run it again after adding a line below."""
import concurrent.futures, pathlib, re, urllib.request

VERSION = "1.1.311"
ICONS = """
plus add
xmark dismiss
xmark.square dismiss_square
chevron.left chevron_left
chevron.right chevron_right
chevron.down chevron_down
chevron.up chevron_up
arrow.left arrow_left
arrow.right arrow_right
arrow.up arrow_up
arrow.down arrow_down
arrow.down.to.line arrow_download
arrow.clockwise arrow_clockwise
arrow.up.right arrow_up_right
arrow.uturn.backward arrow_undo
arrow.left.arrow.right arrow_swap
arrow.up.left.and.arrow.down.right arrow_maximize
arrow.triangle.2.circlepath arrow_sync
sidebar.left panel_left
sidebar.right panel_right
magnifyingglass search
1.magnifyingglass search
plus.magnifyingglass zoom_in
minus.magnifyingglass zoom_out
globe globe
folder folder
folder.fill folder f
folder.badge.plus folder_add
folder.fill.open folder_open f
doc document
doc.fill document f
doc.plaintext book_open
doc.on.clipboard clipboard_paste
command flash
macwindow.badge.plus window_new
macwindow window
eyeglasses eye_off
square.stack.3d.up layer
square.and.arrow.down arrow_download
square.and.arrow.down.on.square arrow_import
square.and.arrow.up share
printer print
link link
rectangle square
rectangle.topthird.inset.filled panel_top_contract
rectangle.split.2x1 split_vertical
square.on.square square_multiple
plus.square.on.square square_multiple
menubar.rectangle navigation
chevron.left.forwardslash.chevron.right code
camera camera
camera.fill camera f
pip picture_in_picture
hammer wrench_screwdriver
hammer.fill wrench_screwdriver f
wrench.and.screwdriver.fill wrench f
clock clock
trash delete
star star
star.fill star f
pin pin
pin.slash pin_off
speaker.slash speaker_mute
speaker.wave.2 speaker_2
pencil edit
puzzlepiece.extension puzzle_piece
chart.bar data_bar_vertical
info.circle info
exclamationmark.triangle.fill warning f
questionmark.circle question_circle
power power
gearshape settings
return arrow_enter_left
checkmark checkmark
checkmark.circle.fill checkmark_circle f
lock.fill lock_closed f
lock.open lock_open
key key
hand.raised hand_right
shield shield
shield.fill shield f
person person
person.fill person f
person.2.fill people f
person.badge.plus person_add
bookmark.fill bookmark f
flask.fill beaker f
book.fill book f
house.fill home f
briefcase.fill briefcase f
gamecontroller.fill games f
music.note music_note_2 f
heart.fill heart f
graduationcap.fill hat_graduation f
cart.fill cart f
paintbrush.fill paint_brush f
leaf.fill leaf_one f
moon.fill weather_moon f
bolt.fill flash f
film.fill filmstrip f
terminal.fill window_console f
airplane airplane f
cup.and.saucer.fill drink_coffee f
dumbbell.fill dumbbell f
sparkles sparkle f
flame.fill fire f
tray.fill mail_inbox f
lightbulb.fill lightbulb f
envelope.fill mail f
bubble.left.fill chat f
newspaper.fill news f
calendar calendar_ltr f
creditcard.fill payment f
map.fill map f
ellipsis more_horizontal
line.3.horizontal navigation
slider.horizontal.3 options
keyboard keyboard
externaldrive hard_drive
minus subtract
paintpalette color
crop crop
arrow.down.circle arrow_circle_down
translate translate
dot.circle.and.pointer.arrow cursor_click
rectangle.split.3x1 layout_column_three
macwindow.on.rectangle window_multiple
wrench.and.screwdriver wrench_screwdriver
hand.wave hand_wave
app.badge apps
folder.badge.minus folder_prohibited
star.slash star_off
minus.circle subtract_circle
xmark.circle dismiss_circle
"""


def shape(line):
    name, icon, *rest = line.split()
    style = "filled" if rest else "regular"
    for candidate in (f"{icon}_20_{style}", f"{icon}_24_{style}", f"{icon}_16_{style}"):
        try:
            with urllib.request.urlopen(f"https://unpkg.com/@fluentui/svg-icons@{VERSION}/icons/{candidate}.svg") as r:
                svg = r.read().decode()
        except urllib.error.HTTPError:
            continue
        size = int(re.search(r'viewBox="0 0 (\d+)', svg)[1])
        return name, size, " ".join(re.findall(r'\bd="([^"]+)"', svg))
    return name, 0, icon


rows = ICONS.strip().splitlines()
assert len({r.split()[0] for r in rows}) == len(rows), "an icon is listed twice"
with concurrent.futures.ThreadPoolExecutor(12) as pool:
    shapes = list(pool.map(shape, rows))
missing = [name for name, size, path in shapes if not size or not path]
if missing:
    raise SystemExit(f"Could not download {', '.join(missing)}")
out = [f"""<!-- Microsoft Fluent UI System Icons {VERSION} (subset for Tuff)
MIT License
Copyright (c) Microsoft Corporation.
Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:
The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.
THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE. -->

<svg width="0" height="0" aria-hidden="true" style="position:absolute" xmlns="http://www.w3.org/2000/svg">"""]
out += [f'<symbol id="i-{name}" viewBox="0 0 {size} {size}"><path d="{path}"/></symbol>'
        for name, size, path in sorted(shapes)]
out += ["</svg>", ""]
target = pathlib.Path(__file__).parent.parent / "src/chrome/icons.svg"
target.write_text("\n".join(out), encoding="utf-8")
print(len(shapes), "icons")
