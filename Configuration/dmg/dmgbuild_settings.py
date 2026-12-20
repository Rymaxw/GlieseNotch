import os

APP_PATH = os.environ.get('DMG_APP_PATH')
VOLUME_NAME = os.environ.get('DMG_VOLUME_NAME', 'Gliese')
BACKGROUND = os.environ.get('DMG_BACKGROUND', '')
BADGE_ICON = os.environ.get('DMG_BADGE_ICON', '')

if not BACKGROUND:
    candidate = os.path.join(os.path.dirname(__file__), '.background', 'background.tiff')
    if os.path.exists(candidate):
        BACKGROUND = candidate

volume_name = VOLUME_NAME
format = 'UDZO'
compression_level = 9

files = [APP_PATH] if APP_PATH else []
symlinks = {'Applications': '/Applications'}

background = BACKGROUND


window_rect = ((0, 0), (660, 400))

icon_size = 128

app_basename = os.path.basename(APP_PATH) if APP_PATH else 'Gliese.app'
icon_locations = {
    app_basename: (150, 180),
    'Applications': (510, 180),
}

show_statusbar = False
show_tabview = False
show_toolbar = False

if BADGE_ICON and os.path.exists(BADGE_ICON):
    badge_icon = BADGE_ICON
