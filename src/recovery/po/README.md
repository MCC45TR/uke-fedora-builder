# Recovery message catalogs

The picker covers English and the 98 locale codes represented by Fedora's
installed Plasma catalogs in December 2026. The inventory includes the
Plasma shell, desktop, login and applets. To compare a new Fedora installation
with these sources, run these commands from the recovery source directory.

```bash
{ echo en; printf '%s\n' /usr/share/locale/*/LC_MESSAGES/plasma*.mo | cut -d/ -f5; } | LC_ALL=C sort -u
printf '%s\n' po/*.po | sed 's|^po/||;s/\.po$//' | LC_ALL=C sort
```

The original Turkish UI remains available throughout Recovery. All catalogs
supply a native language name and the eight main tile titles. Other languages
have partial navigation, settings and file labels. Missing messages use
English. The interface follows Fedora LANG at startup when available.
The language button on Home changes the session language. Settings offers
the same picker and saves the choice under the normal authorization rules.
The keyboard layout has its own setting.

Grafit draws complete shaped labels for scripts outside the boot font.
These include the Arabic, Indic and East Asian labels. This coverage applies
to the catalog phrases. It does not add general text shaping, a mirrored
layout or additional input methods.

## Maintaining translations

Keep UTF-8 PO files sorted by English msgid. The offline packer accepts
one quoted line for each msgid and msgstr with escaped newlines, no plural
or context sections. Omit untranslated entries. Run the following commands
on a Fedora development host with the Pango, Cairo, zlib and Noto fonts
used to render the labels.

```bash
export LC_ALL=C
g++ -std=c++20 -Wall -Wextra -Werror po/pack.cpp -o /tmp/uke-pack-catalogs \
    $(pkg-config --cflags --libs pangocairo zlib)
/tmp/uke-pack-catalogs po/*.po
```

Keep the regenerated GNU MO files, labels.bin and i18n_data.hpp together.
The header embeds the catalog bytes with GCC or Clang. The ordinary build
uses these fixed inputs. Neither Pango nor host locale files are required
by the installed executable. The existing UI test walks every language
and decodes each label mask.

## Credits

The language inventory and native language names follow the KDE Plasma and
KDE Frameworks translation teams' locale metadata, including plasma-workspace
6.8.4 and KF6 6.33.0. Common UI terms follow the corresponding language teams'
terminology in Fedora's Plasma, KDE Frameworks, Dolphin, Konsole, Ark and KDE
utilities catalogs. Recovery's Turkish translations come from Grafit.
Language variants share some translations. Community review of new entries
is welcome. The shaped labels are text rendered with Pango and the installed
Noto fonts.
