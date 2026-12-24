#!/usr/bin/env python3
"""Writes Tuff.App/Ui/IconData.cs: the shapes of the icons the Windows app shows, by the SF Symbol names the other apps use.

They are Microsoft's Fluent System Icons (MIT licence, https://github.com/microsoft/fluentui-system-icons): Apple's symbols may
only be used on Apple's systems. Run it again after adding a line below."""
import concurrent.futures, pathlib, re, urllib.request

VERSION = "1.1.311"
ICONS = """
plus add
alarm clock_alarm
app.connected.to.app.below.fill plug_connected
arrow.triangle.turn.up.right.diamond directions
circle.hexagongrid cookies
contextualmenu.and.cursorarrow cursor_click
ladybug bug
lock.shield shield_lock
network.badge.shield.half.filled shield_globe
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
arrow.up.forward.app open
arrow.down.circle.fill arrow_circle_down f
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
doc.on.doc copy
doc.on.clipboard clipboard_paste
scissors cut
command flash
macwindow.badge.plus window_new
macwindow window
eyeglasses eye_off
eye eye
eye.slash eye_off
square.stack.3d.up layer
square.and.arrow.down arrow_download
square.and.arrow.down.on.square arrow_import
square.and.arrow.up share
printer print
link link
rectangle square
rectangle.topthird.inset.filled panel_top_contract
rectangle.split.2x1 split_vertical
rectangle.on.rectangle square_multiple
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
clock.fill history
clock.arrow.circlepath history
trash delete
trash.fill delete f
star star
star.fill star f
pin pin
pin.fill pin f
pin.slash pin_off
speaker.slash speaker_mute
speaker.slash.fill speaker_mute f
speaker.wave.2 speaker_2
speaker.wave.2.fill speaker_2 f
pencil edit
puzzlepiece.extension puzzle_piece
puzzlepiece.extension.fill puzzle_piece f
chart.bar data_bar_vertical
info.circle info
info.circle.fill info f
exclamationmark.triangle warning
exclamationmark.triangle.fill warning f
questionmark.circle question_circle
power power
gearshape settings
gearshape.fill settings f
archivebox archive
equal.circle.fill calculator f
return arrow_enter_left
checkmark checkmark
checkmark.circle.fill checkmark_circle f
circle circle
lock lock_closed
lock.fill lock_closed f
lock.open lock_open
key.fill key f
key key
mic mic
mic.fill mic f
video video
video.fill video f
location location
location.fill location f
bell alert
bell.fill alert f
hand.raised hand_right
hand.raised.fill hand_right f
shield shield
shield.fill shield f
shield.slash shield_dismiss
person person
person.fill person f
person.crop.circle person_circle
person.2 people
person.2.fill people f
person.badge.plus person_add
bookmark bookmark
bookmark.fill bookmark f
flask.fill beaker f
book.fill book f
book book
house home
house.fill home f
briefcase.fill briefcase f
gamecontroller.fill games f
music.note music_note_2 f
heart.fill heart f
graduationcap.fill hat_graduation f
cart.fill cart f
paintbrush paint_brush
paintbrush.fill paint_brush f
leaf.fill leaf_one f
moon.fill weather_moon f
moon weather_moon
sun.max weather_sunny
sun.max.fill weather_sunny f
bolt.fill flash f
bolt flash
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
phone.fill call f
building.2.fill building f
mappin.and.ellipse location
envelope mail
bubble.left.fill chat f
newspaper.fill news f
calendar calendar_ltr f
creditcard.fill payment f
creditcard payment
map.fill map f
ellipsis more_horizontal
line.3.horizontal navigation
slider.horizontal.3 options
play.fill play f
pause.fill pause f
stop.fill stop f
backward.fill previous f
forward.fill next f
textformat text_font
textformat.size text_font_size
character.bubble translate
keyboard keyboard
icloud cloud
icloud.fill cloud f
externaldrive hard_drive
photo image
photo.on.rectangle image_multiple
iphone phone
laptopcomputer laptop
paperplane send
paperplane.fill send f
qrcode qr_code
minus subtract
rectangle.portrait.and.arrow.right sign_out
accessibility accessibility
paintpalette color
paintpalette.fill color f
crop crop
moon.zzz sleep
list.bullet list
magnet arrow_circle_down
network cloud_flow
ipad tablet
desktopcomputer desktop
equal.circle calculator
arrow.down.circle arrow_circle_down
number.square number_symbol_square
bubble.left chat
checkmark.circle checkmark_circle
heart heart
flask beaker
briefcase briefcase
gamecontroller games
graduationcap hat_graduation
cart cart
leaf leaf_one
film filmstrip
flame fire
tray mail_inbox
lightbulb lightbulb
phone call
building.2 building
newspaper news
map map
cup.and.saucer drink_coffee
dumbbell dumbbell
translate translate
text.line.2.summary text_bullet_list_square_sparkle
dot.circle.and.pointer.arrow cursor_click
arrow.up.and.down arrow_bidirectional_up_down
arrow.counterclockwise arrow_counterclockwise
lock.open.fill lock_open f
rectangle.split.3x1 layout_column_three
macwindow.on.rectangle window_multiple
wrench.and.screwdriver wrench_screwdriver
backward previous
gobackward arrow_counterclockwise
highlighter highlight
signature signature
scribble ink_stroke
line.diagonal line
arrow.up.right.square open
oval oval
text.bubble comment
note.text note
rectangle.dashed select_all_off
drop.halffull blur
paintbrush.pointed ink_brush
textbox textbox
play.rectangle slide_play
sidebar.squares.left panel_left_contract
rotate.left arrow_rotate_counterclockwise
rotate.right arrow_rotate_clockwise
chart.bar.doc.horizontal document_data
waveform sound_wave_circle
captions.bubble closed_caption
person.crop.rectangle contact_card
arrow.triangle.branch branch_fork
curlybraces braces
arrow.up.arrow.down arrow_sort
arrow.up.to.line arrow_upload
bell.slash alert_off
eject arrow_eject
gift gift
hand.tap cursor_click
hand.wave hand_wave
tag tag
eyedropper eyedropper
timer timer
pause pause
play play
photo.badge.plus image_add
filemenu.and.selection apps_list
trash.slash delete_off
arrow.turn.up.right arrow_forward
app.badge apps
app.dashed app_generic
checkmark.shield shield_checkmark
exclamationmark.shield shield_error
bubble.left.and.text.bubble.right chat_multiple
location.slash location_off
mic.slash mic_off
video.slash video_off
speaker speaker_0
rectangle.stack collections
folder.badge.minus folder_prohibited
star.slash star_off
minus.circle subtract_circle
rectangle.badge.minus panel_right_contract
pip.enter picture_in_picture_enter
pip.exit picture_in_picture_exit
arrow.right.to.line arrow_export_ltr
circle.slash prohibited
circle.fill circle f
rectangle.stack.badge.minus group_dismiss
arrow.uturn.left arrow_hook_up_left
square.and.pencil compose
doc.text document_text
doc.richtext document_pdf
arrow.up.forward.square open
arrow.uturn.forward arrow_redo
arrow.up.circle arrow_circle_up
arrow.left.and.right arrow_bidirectional_left_right
arrow.left.and.right.righttriangle.left.righttriangle.right flip_horizontal
arrow.up.and.down.righttriangle.up.righttriangle.down flip_vertical
bounds.size.width auto_fit_width
character.book.closed book_letter
character.cursor.ibeam textbox
checkerboard.rectangle transparency_square
checkmark.seal checkmark_starburst
xmark.circle dismiss_circle
plus.circle add_circle
ellipsis.circle more_circle
chevron.up.chevron.down chevron_up_down
cursorarrow cursor
cursorarrow.click cursor_click
gobackward.10 skip_back_10
goforward.10 skip_forward_10
internaldrive hard_drive
list.bullet.rectangle text_bullet_list_square
note.text.badge.plus note_add
number number_symbol
pencil.tip pen
pencil.tip.crop.circle calligraphy_pen
photo.stack image_multiple
quote.opening text_quote
rectangle.expand.vertical auto_fit_height
rectangle.portrait rectangle_portrait_location_target
rectangle.split.1x2 split_horizontal
ruler ruler
eraser eraser
underline text_underline
strikethrough text_strikethrough
hand.draw draw_shape
square.grid.2x2 grid
square.stack layer
tablecells table
text.alignleft text_align_left
text.cursor cursor_hover
text.viewfinder scan_text
textformat.abc text_proofing_tools
textformat.size.larger font_increase
textformat.size.smaller font_decrease
wand.and.stars wand
arrow.down.left arrow_down_left
drop drop
play.display presenter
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
for name, size, data in shapes:
    if not size:
        print("No such icon:", name, data)
out = ["// Made by scripts/icons.py from Microsoft's Fluent System Icons (MIT licence). Don't edit.", "namespace Tuff;", "",
       "public static class IconData", "{", "    /// <summary>The side of the square each shape is drawn in, and the shape.</summary>",
       "    public static readonly Dictionary<string, (int Size, string Path)> All = new()", "    {"]
out += [f'        ["{n}"] = ({s}, "{d}"),' for n, s, d in shapes if s]
out += ["    };", "}", ""]
target = pathlib.Path(__file__).parent.parent / "Tuff.App/Ui/IconData.cs"
target.parent.mkdir(parents=True, exist_ok=True)
target.write_text("\n".join(out))
print(len(shapes), "icons")
