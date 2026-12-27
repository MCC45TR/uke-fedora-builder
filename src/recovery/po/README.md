# Recovery message catalogs

The picker covers English and the 98 locale codes represented by Fedora's
installed Plasma catalogs in December 2026. The inventory includes the
Plasma shell, desktop, login and applets. To compare a new Fedora installation
with these sources, run these commands from the recovery source directory.

```bash
{ echo en; printf '%s\n' /usr/share/locale/*/LC_MESSAGES/plasma*.mo | cut -d/ -f5; } | LC_ALL=C sort -u
printf '%s\n' po/*.po | sed 's|^po/||;s/\.po$//' | LC_ALL=C sort
```

Each of the 99 catalogs contains all 1,184 Grafit messages. The same
language applies to the lock screen and calendar, file manager, backups,
network and USB tools, disk operations, installation, diagnostics, health,
repair, memory, terminal controls and settings. Turkish keeps contextual
wording where a short English label has several meanings. Technical names,
commands, confirmation phrases, user content, raw logs and backend output
retain their original spelling. Unknown system messages use the source text.

Grafit follows Fedora LANG at startup when available. The language button
on Home changes the session language. Settings offers the same picker and saves the choice under the normal authorization rules.
The keyboard layout has its own setting.

Grafit draws pre-shaped labels for scripts outside the boot font.
Arabic, Persian, Hebrew and Uyghur use right-to-left paragraphs even when
a label starts with an acronym. Slot letters and numeric values stay in
left-to-right order next to the shaped phrase. The signed glyph atlas includes words and East Asian characters for line breaks.
General text shaping for
arbitrary filenames, terminal output and other free text is outside the
catalog renderer.

## Maintaining translations

Keep UTF-8 PO files sorted by English msgid. The offline packer accepts
one quoted line for each msgid and msgstr with escaped newlines, no plural
or context sections. Include every ID even when the translated spelling is identical. Run the following commands
on a Fedora development host with the Pango, Cairo, zlib and Noto fonts
used to render the labels.

```bash
export LC_ALL=C
g++ -std=c++20 -Wall -Wextra -Werror po/pack.cpp -o /tmp/uke-pack-catalogs \
    $(pkg-config --cflags --libs pangocairo zlib)
/tmp/uke-pack-catalogs po/*.po
g++ -std=c++20 -Wall -Wextra -Werror po/check.cpp -o /tmp/uke-check-catalogs
/tmp/uke-check-catalogs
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
translations in Fedora's Plasma and KDE Frameworks catalogs, including
KIO, Kirigami, KWin, Dolphin, Konsole, Ark, KDE Partition Manager, KDE
Connect, Discover, Okular, Gwenview, Kate and other KDE utilities. Recovery's Turkish translations come from Grafit.
Language variants share some translations. Local MADLAD-400-3B-MT inference
assisted with draft translations. Calendar names follow Fedora locale data
where available. New translations still need review by native speakers. The shaped labels are text rendered with Pango and the installed
Noto fonts.
