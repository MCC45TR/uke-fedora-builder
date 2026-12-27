// SPDX-License-Identifier: MIT
// Navigation only. All privileged operations go through the existing touch and account gates.
int origin = -1, vaultShortcut = 0;
void openSection(int index) {
    section = index;
    origin = -1;
    go(SectionMenu);
}
void sectionDraw() {
    struct Link { int id, image; string title, detail; };
    vector<Link> links;
    if (section == 2) {
        heading(L("Yedekleme", "Backup"));
        links = {
            {CopyToUsb, artwork::copyFiles, L("USB’ye dosya kopyala", "Copy files to USB"),
             L("Öğeleri seç ve kopyayı doğrula", "Select files and verify the copy")},
            {VaultUsb, artwork::encryptedBackup, L("Şifreli USB yedeği", "Encrypted USB backup"),
             L("Tam veya artımlı", "Full or incremental")},
            {VaultRemote, artwork::netBackup, L("SSH üzerinden yedekle", "Back up over SSH"),
             L("Şifreli uzak yedek", "Encrypted remote backup")},
            {VaultSnapshots, artwork::snapshot, L("Btrfs anlık görüntüleri", "Btrfs snapshots"),
             L("Oluştur veya yazılabilir kopya al", "Create a snapshot or writable copy")},
            {VaultArchives, artwork::archive, L("Arşivleri incele", "Browse archives"),
             L("İçeriği gör ve klasöre çıkar", "Review and extract to a folder")},
            {548, artwork::storage, L("Yedekleme araçları", "Backup tools"),
             L("Boş alan ve önbellek", "Free space and cache")}};
    } else if (section == 5) {
        heading(L("Onarım", "Repair"));
        links = {
            {550, artwork::diagnose, L("Sistemi denetle", "Check system"),
             L("Otomatik tanılama ve RPM bütünlüğü", "Diagnostics and RPM integrity")},
            {OpenDnf, artwork::dnf, L("Fedora paketleri", "Fedora packages"),
             L("DNF ile güncelle veya onar", "Update or repair with DNF")},
            {OpenFs, artwork::fsCheck, L("Dosya sistemi", "File system"),
             L("ext4 denetimi ve onarım", "Check and repair ext4")},
            {OpenKernelRestore, artwork::kernelRescue, L("Çekirdeği denetle", "Check kernel"),
             L("Yerel vmlinuz dosyasını doğrula", "Verify the local vmlinuz file")},
            {ChrootPage, artwork::chroot, "Terminal",
             L("Rust kabuğu veya Fedora chroot", "Rust shell or Fedora chroot")},
            {OpenDiagnostics, 4, L("Tanılama", "Diagnostics"), L("Açılış kayıtları", "Boot logs")}};
    } else if (section == 6) {
        heading(L("Sistem ve disk", "System and disk"));
        links = {
            {549, artwork::imageZip, L("Sistem arşivleri", "System archives"),
             L("GitHub, yerel ZIP ve USB", "GitHub, local ZIP and USB")},
            {SlotMenu, artwork::channel, L("Açılış ve yuvalar", "Boot and slots"),
             L("Etkin yuva ", "Active slot ") + slotLabel()},
            {OpenPlanner, 6, L("Bölümleme", "Partitioning"),
             installation.valid ? string(t(installation.label(false))) : L("Mevcut düzen ve yeni plan", "Current layout and new plan")},
            {3130, artwork::storage, L("Bölüm yöneticisi", "Partition manager"), L("GPT haritası ve USB düzenleme","GPT map and USB edits")},
            {3110, artwork::inspection,L("Performans","Performance"),"RAM · CPU · ZRAM · I/O"},
            {ResetMenu, artwork::cleanSystem, L("Fedora’yı sıfırla", "Reset Fedora"),
             L("Dosyaları koru veya temiz kur", "Keep files or start fresh")}};
    } else {
        heading(L("Ayarlar", "Settings"));
        links = {
            {SettingsFirst, 7, L("Ekran ve görünüm", "Display and appearance"),
             L("Ölçek, parlaklık, tema ve yön", "Scale, brightness, theme and rotation")},
            {SettingsFirst+1, artwork::sessionLock, L("Güvenlik ve gizlilik", "Security and privacy"),
             L("Parola, bekleme kilidi ve paylaşım", "Password, idle lock and sharing")},
            {SettingsFirst+3, artwork::usbTools, L("Dil ve giriş", "Language and input"),
             L("Klavye düzeni ve bağlı aygıtlar", "Keyboard layout and devices")},
            {SettingsFirst+7, artwork::inspection, L("Hakkında", "About"),
             L("Cihaz, sürümler ve kurulum", "Device, versions and installation")},
            {SettingsFirst+6, artwork::archive, L("Günlükler", "Logs"),
             L("Hataları göster ve raporu dışa aktar", "Review errors and export a report")},
            {SettingsFirst+5, artwork::channel, L("Açılış ve yuvalar", "Boot and slots"),
             L("Sonraki açılış hedefi", "Next boot target")}};
    }
    const int columns = vertical ? 1 : 2, rows = int(links.size()) / columns;
    Rect area = content();
    area.h = min(area.h, rows * u(vertical ? 155 : 148));
    for (int i = 0; i < int(links.size()); ++i) {
        const auto &link = links[i];
        card(area.cell(readingColumn(i%columns,columns), i / columns, columns, rows, u(15)), link.id,
             link.title, link.detail, link.image);
    }
}
bool sectionPress(int id) {
    if (page == SectionMenu && id != Back && id != ToHome)
        origin = section;
    if (id == ChrootPage) {
        section = 5;
        go(Chroot);
    } else if (id == OpenSsh) {
        netOpen(3);
    } else if (id == DeviceInfo) {
        statusPage = 0;
        statusOpen = true;
    } else if (id == CopyToUsb) {
        begin(FileAuth, Backup);
    } else if (id == OpenFs) {
        fsState = 0;
        begin(FileAuth, FsCheck);
    } else if (id == OpenPlanner) {
        begin(FileAuth, Planner);
    } else if (id == OpenDiagnostics) {
        section = 4;
        logTab = 0;
        previousBoot = false;
        begin(FileAuth, Diagnostics);
    } else if (id >= VaultUsb && id <= VaultArchives) {
        if (touchPress && (page == SectionMenu || (id == VaultArchives && page == Manager))) {
            netOpen(4);
            vaultShortcut = array{VUsb, VSsh, VSnap, VFiles}[id - VaultUsb];
        }
    } else if (id == OpenKernelRestore) {
        if (touchPress && page == SectionMenu) {
            netOpen(5);
            vaultShortcut = 682;
        }
    } else if (id == HealthStorage || id == HealthThermal) {
        section = 3;
        healthTab = id == HealthStorage ? 4 : 2;
        go(Health);
    } else
        return false;
    return true;
}

