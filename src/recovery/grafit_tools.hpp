// SPDX-License-Identifier: MIT
int logTab = 0, healthTab = 0, usbTab = 0;
bool devChannel = true;
Page qrBack = Home;
static constexpr const char *qrBits[] = {
    "1111111011110010001000100011111111000001000011100111110000010000011011101001010100000101011010"
    "1110110111010001101111100111000101110110111010001110101111110000101110110000010010100001110101"
    "1001000001111111101010101010101010101111111000000001100111100011000100000000110110100100101101"
    "0000011010000010000010110100011001101010101111110110111011001001001011011010001110011000010000"
    "0100111000100111010011001011011000010001000100110011101101100101011011110010101010011010010110"
    "1000011110011000111101010011111000100101100100001011111111001011111011111000001010101001111001"
    "1010100010101001111100011111001000101000001001000110110111110010110000010010111100000101110001"
    "0001011111010101001101101010010001111001000001011110001011100001100110001110110101011010101110"
    "1100111101100000011110111000011001101110111001110011110010011010111110001000000001100011110001"
    "0001000101011111111001011101100101111010101001000001001010000100110111000101011011101010100011"
    "0000111111111000110111010110111111010100001010010010111010010100010001010011001000110000010100"
    "0101010101010011000111111111101010111101011101100110000",
    "1111111001001011011100110011111111000001000111101000111010010000011011101011101001000000011010"
    "1110110111010011100000011001010101110110111010001000110111011100101110110000010010001011101111"
    "1001000001111111101010101010101010101111111000000001110110101100111000000000111011111011010111"
    "1011001110001000101100110110100110011000000010100001101101000110101010100011100111100010010010"
    "1011100111100100001001101111000011001101110111111010101110100000111001100100011000011101111110"
    "0101101000100100101011001000101010010111101101101111100000010110111111010101011110001000111010"
    "1000011010000110111001111001100101111101000110011010100010110111011100010110111011101011100100"
    "0110001010000011101100110011110110000111001000110001000010011100001010000111111111000010101000"
    "0010111010001011100110001101111110101000100010110111001111011101111110011000000001101000010000"
    "1111000101001111111010100100100001111010111111000001010010001010101101000110001011101010001000"
    "1101110011111100110111010001111000000100110011101010111010101110100010001000001001110000010100"
    "0111001111110111001010111111101001001001011101111011011",
    "1111111001000100010111110011111111000001011011111001011000010000011011101001110000000001001010"
    "1110110111010110100011100001010101110110111010001011001011110100101110110000010101001111000110"
    "0001000001111111101010101010101010101111111000000000000110100110111100000000111110111110101101"
    "0100111101010101110000001000000111110010010001100010111001011001001000101010001101000100111110"
    "0111000010011100110000011011010100011100001011011110000001100111011101111000110100010101110010"
    "0010011111001100111111000110111001000110000101111000101110110000110000101001000011110101110111"
    "0010011100000111111110010011000010101111111001101000000101001100101110111010011000101100101001"
    "1101010111011100010110100011011000111011001110011101011100100110100010101111111001110010101001"
    "1101110101111001010110100111100101010110100001100000101101010001111111010000000001110000000111"
    "1011000101101111111010111001100001011010101101000001000110011001011011000101001011101011110001"
    "0100101011111101110111010111011101111111111001011110111010110001111010110110100100010000010101"
    "0110000010100011100100111111101100101111001011110100010",
    "1111111001000000101101110011111111000001011011011001000000010000011011101001110011001011010010"
    "1110110111010110101110101000110101110110111010001010100111000100101110110000010101000110010101"
    "0001000001111111101010101010101010101111111000000000000100110101100100000000111110111110110001"
    "0010010101010100111000001000100101111010010001000100111101011111100001000100000100110110101110"
    "0001001010000000110000001010110100000100111001011010010011001111011001011100100100000100010011"
    "0110011100001000010001000000101011100110000111110010111110110001111010101111010011110001110010"
    "1100100000000101111010010001001011001110111001000011000011001100110110000110011100101111111001"
    "1110000011011100011101001000011000111010000010011101011101100110100010100010011001110100010000"
    "0101110101101000100110010100110000010110100011100000101001000010111111010000000001110000011110"
    "0011000101101111111010011001101010111010101101000001000010010100001011000101011011101011010000"
    "0111001011111101110111010110011101011110111001011110111010100001111010110001100000010000010111"
    "0110000111111010100100111111101010101001000011110100010",
    "1111111011110010110001100011111111000001010010110101010100010000011011101001000111011101111010"
    "1110110111010000110001110011000101110110111010100110100011001010101110110000010111011100100011"
    "0101000001111111101010101010101010101111111000000001100010100100010000000000111001101101110100"
    "0110001111100110100010110001001110100011011000101010111101101111011110011110100011010000110111"
    "0111011101101100100011011110011001101000100010111111101110001111001111101001110110110110100011"
    "0011000100010011010111111101101010110010100000000010001010100100110101110010101001101101101101"
    "0110101101001100110111010011001100001001101111111111010001100011110000110011010000010101001110"
    "1101001110000001111001100010100011000011000011001110111110110110100011010111001100010111010101"
    "0111101000111011110010000100000010000010111110100111110010011000111111001000000001110100110111"
    "0001000111101111111001101111010101101010101011000001011011010001010111000100001011101001000110"
    "0000100111111000010111010000001111011110001001001110111010100100010001000110011111110000010111"
    "0010000000000100000000111111101111110110011001100010001"};
static constexpr const char *qrData[][3] = {
    {"USB-07", "USB veri bağlantısı yok",
     "Veri kablosunu ve bilgisayarın USB girişini kontrol et. Bağlantıyı yeniden dene."},
    {"BOOT-21", "Hizmet zaman aşımına uğradı",
     "Önceki açılış kaydındaki zaman aşımını incele. USB aygıtlarını ayırıp yeniden dene."},
    {"PST-03", "Beklenmeyen kapanış kaydı",
     "Önceki çekirdeğin kaydı bulundu. Yeniden başlatmadan önce pstore kaydını dışa aktar."},
    {"BKP-02", "Yedek doğrulanamadı",
     "Hedefteki dosya kaynakla eşleşmiyor. Kaynağı koru ve başka bir bellekte yeniden dene."},
    {"SLOT-04", "Yuva henüz hazır değil",
     "Seçilen çekirdeğin açılış imajı ve geri dönüş yolu doğrulanamadı. Etkin yuvayı koru."}};
void showQR(int i, Page back) {
    qrIndex = i;
    qrBack = back;
    go(Code);
}
void paragraphs(Rect r, string_view s, int size, Color c) {
    int step = u(size + 9);
    int width = max(10, r.w * 10 / (6 * u(size)));
    while (!s.empty() && r.h >= step) {
        size_t n = s.find('\n');
        if (n == s.npos)
            n = s.size();
        if (n > size_t(width)) {
            size_t space = s.rfind(' ', width);
            n = space == s.npos || space == 0 ? width : space;
            while (n && (s[n] & 192) == 128)
                --n;
        }
        label({r.x, r.y, r.w, step}, s.substr(0, n), size, c);
        s.remove_prefix(n);
        if (!s.empty() && (s.front() == ' ' || s.front() == '\n'))
            s.remove_prefix(1);
        r.y += step;
        r.h -= step;
    }
}
Rect band(int y, int h) const {
    auto a = content();
    return {a.x, a.y + a.h * y / 100, a.w, a.h * h / 100};
}
void codeDraw() {
    const auto &e = qrData[qrIndex];
    heading(string("QR   ·   ") + e[0]);
    Rect a = content(), r = a.cell(0, 0, vertical ? 1 : 2, vertical ? 2 : 1),
         d = a.cell(vertical ? 0 : 1, vertical ? 1 : 0, vertical ? 1 : 2, vertical ? 2 : 1);
    int step = min(r.w, r.h) * 85 / 4100;
    int x = r.x + (r.w - 41 * step) / 2, y = r.y + (r.h - 41 * step) / 2;
    p.box(x, y, 41 * step, 41 * step, 0xffffff);
    for (int i = 0; i < 1089; i++)
        if (qrBits[qrIndex][i] == '1')
            p.box(x + (i % 33 + 4) * step, y + (i / 33 + 4) * step, step, step, 0);
    panel(d, cell);
    d = d.pad(u(28), u(28));
    label(d.cell(0, 0, 1, 5), e[1], 23, blue);
    d.y += d.h / 5;
    d.h = d.h * 4 / 5;
    paragraphs(d,
               string(e[2]) + "\n\n" +
                   L("Kod yalnızca hata kimliğini ve kısa açıklamayı içerir.",
                     "Only the code and brief explanation are included."),
               19, fg);
}
string logTitle(int i) const {
    return array{L("Bu açılış", "Current boot"), L("Önceki açılış", "Previous boot"),
                 string("pstore"), L("Sistem özeti", "System summary")}[i];
}
void loadLog() {
    logOffset = 0;
    if (b && authenticated())
        diag = grafit::diagnostics(health, slot, tr);
}
void exportLog() {
    string data;
    for (int i = 0; i < 4; i++)
        if (recordMask & (1 << i)) {
            string s = i == 0   ? diag.current
                       : i == 1 ? diag.previous
                       : i == 2 ? diag.pstore
                                : versionText() + " · " + slotLabel() + " · " + health.uptime;
            if (!s.empty() && s != "—")
                data += logTitle(i) + "\n" + s + "\n";
        }
    if (data.empty()) {
        notice(L("Aktarılacak kayıt yok.", "No records to export."), Diagnostics);
        return;
    }
    string target = "usb/Uke-Recovery-" + to_string(time(nullptr)) + ".txt";
    if (fileOp(11, data, target))
        notice(L("Özet USB’ye kaydedildi", "Summary exported") + "   ·   " + target, Diagnostics);
}
void diagnosticDraw() {
    heading(L("Tanılama", "Diagnostics"));
    choices(band(0, 10), LogTab,
            {L("Özet", "Summary"), L("Hatalar", "Errors"), L("Açılış olayları", "Boot events"), "pstore",
             L("Rapor", "Report"), L("Hata yardımı", "Error help")},
            logTab);
    if (logTab == 5) {
        for (int i = 0; i < 5; ++i) {
            const auto &item = qrData[i];
            auto r = band(15, 82).cell(0, i, 1, 5, u(8));
            card(r, CodeFirst + i, string(item[0]) + "   ·   QR",
                 tr ? string(item[1]) : array<string, 5>{"No USB data link", "Boot timeout",
                 "Unexpected shutdown", "Backup mismatch", "Slot unavailable"}[i]);
        }
        return;
    }
    if (logTab == 4) {
        panel(band(15, 51), cell);
        for (int i = 0; i < 4; i++)
            toggle(band(16 + i * 12, 11).pad(u(18), 0), LogFirst + i, logTitle(i),
                   recordMask & (1 << i));
        label(band(66, 11),
              L("USB’ye yalnızca kimliksiz özet yazılır.",
                "Only anonymized summaries are written to USB."),
              17, muted);
        chip(band(80, 12), recordMask ? ExportNow : 0, L("USB’ye aktar", "Export to USB"), true);
        return;
    }
    if (logTab != 3)
        choices(band(13, 10).cell(0, 0, vertical ? 1 : 2, 1), BootFirst, {logTitle(0), logTitle(1)},
                previousBoot);
    string details = logTab == 3 ? diag.pstore : previousBoot ? diag.previous : diag.current;
    if (details.empty() || details == "—")
        details = L("Erişilebilir kayıt yok.", "No records available.");
    if (logTab == 0) {
        auto r = band(27, 43);
        for (int i = 0; i < 2; i++) {
            auto a = r.cell(i, 0, 2, 1, u(12));
            panel(a, cell);
            a = a.pad(u(17), u(12));
            if (!i) {
                label(a.cell(0, 0, 1, 4), logTitle(previousBoot), 21, fg);
                rowInfo(a.cell(0, 1, 1, 4), L("Çekirdek", "Kernel"),
                        previousBoot ? "—" : health.kernel);
                rowInfo(a.cell(0, 2, 1, 4), L("Yuva", "Slot"), previousBoot ? "—" : slotLabel());
                rowInfo(a.cell(0, 3, 1, 4), L("Çalışma süresi", "Uptime"),
                        previousBoot ? "—" : health.uptime);
            } else
                paragraphs(a, details, 18, fg);
        }
        card(band(73, 20), OpenLog, L("Günlüğü aç", "View log"),
             L("Kimlik bilgileri gizlendi.", "Identifiers hidden."), 4);
    } else {
        Rect a = band(26, 54);
        panel(a, cell);
        a = a.pad(u(17), u(10));
        istringstream s(details);
        string l;
        vector<string> rows;
        while (getline(s, l))
            rows.push_back(l);
        int n = max(1, a.h / u(29));
        logOffset = clamp(logOffset, 0, max(0, int(rows.size()) - n));
        for (int i = 0; i < n && i + logOffset < int(rows.size()); i++)
            label(a.cell(0, i, 1, n), rows[i + logOffset], 18, fg);
        auto controls = [&](int i) { return band(83, 11).cell(i, 0, 4, 1, u(8)); };
        if (logOffset)
            chip(controls(0), LogPrev, "↑");
        if (logOffset + n < int(rows.size()))
            chip(controls(1), LogNext, "↓");
        chip(controls(2), Reload, L("Yenile", "Refresh"));
        if (logTab == 3 && diag.pstore != "—" && !diag.pstore.empty())
            chip(controls(3), CodeFirst + 2, "PST-03  QR");
        else if (previousBoot && details.find(L("Zaman aşımı", "Timeout")) != string::npos)
            chip(controls(3), CodeFirst + 1, "BOOT-21 QR");
        else
            chip(controls(3), OpenExport, L("Dışa aktar", "Export"));
    }
}
void healthDraw() {
    heading(L("Sistem sağlığı", "System health"));
    choices(band(0, 10), HealthTab,
            {L("Genel", "Overview"), L("Pil ve şarj", "Battery"), L("Sıcaklıklar", "Thermals"),
             L("Kurulum", "Installation"), "UFS"},
            healthTab);
    if (healthTab == 4) {
        card(band(15, 20), 0, L("UFS · Yedek blok durumu", "UFS · Spare blocks"),
             health.eol == 1   ? L("Normal", "Normal")
             : health.eol == 2 ? L("Uyarı", "Warning")
             : health.eol == 3 ? L("Kritik", "Critical")
                               : "—",
             artwork::ufs);
        card(band(38, 22), 0, L("Tahmini aşınma · A", "Estimated wear · A"), health.wearA,
             artwork::wearA);
        card(band(63, 22), 0, L("Tahmini aşınma · B", "Estimated wear · B"), health.wearB,
             artwork::wearB);
        chip(band(88, 10), Reload, L("Yenile", "Refresh"));
        return;
    }
    string battery = percentage < 0 ? "—" : to_string(percentage) + "%";
    string keys[] = {L("Pil", "Battery"),
                     "CPU",
                     "GPU",
                     L("Kurulum yaşı", "Install age"),
                     L("Pil sağlığı", "Battery health"),
                     L("Pil sıcaklığı", "Battery temperature"),
                     L("Çalışma süresi", "Uptime"),
                     L("İlk kurulum", "Installed")};
    string values[] = {battery,           health.cpu,           health.gpu,
                       health.installAge, health.batteryHealth, health.batteryTemp,
                       health.uptime,     health.installDate};
    int indices[][4] = {{0, 1, 2, 3}, {0, 4, 5, 6}, {1, 2, 5, 6}, {7, 3, 6, 0}};
    int nx = vertical ? 2 : 4;
    for (int i = 0; i < 4; i++) {
        int k = indices[healthTab][i];
        auto a = band(15, vertical ? 44 : 32).cell(i % nx, i / nx, nx, 4 / nx, u(12));
        panel(a, cell);
        a = a.pad(u(17), u(7));
        label(a.cell(0, 0, 1, 3), keys[k], 18, blue);
        label(a.cell(0, 1, 1, 3), values[k], 27, fg);
        label(a.cell(0, 2, 1, 3),
              k == 0   ? health.charge
              : k == 3 ? health.installDate
              : k == 1 ? L("İşlemci", "Processor")
              : k == 2 ? L("Grafik işlemcisi", "Graphics")
                       : "",
              17, muted);
    }
    auto bottomRow = band(vertical ? 62 : 50, vertical ? 24 : 30);
    if (healthTab == 1) {
        card(bottomRow, 0, health.electrical,
             L("Tahmini dolum süresi · ", "Estimated full in · ") +
                 (health.minutes < 0 ? string("—") : to_string(health.minutes) + L(" dk", " min")),
             artwork::power);
        chip(band(88, 10), Reload, L("Yenile", "Refresh"));
        return;
    }
    auto disk = bottomRow.cell(0, 0, 2, 1, u(12));
    panel(disk, cell);
    disk = disk.pad(u(18), u(10));
    label(disk.cell(0, 0, 1, 3), L("Depolama", "Storage"), 20, fg);
    label(disk.cell(0, 1, 1, 3), total ? to_string(used) + " / " + to_string(total) + " GB" : "—",
          19, muted);
    int y = disk.y + disk.h * 5 / 6;
    p.rounded({disk.x, y, disk.w, u(9)}, u(4), rule);
    if (total > 0)
        p.rounded({disk.x, y, int(int64_t(disk.w) * clamp(used, 0, total) / total), u(9)}, u(4),
                  blue);
    card(bottomRow.cell(1, 0, 2, 1, u(12)), KernelInfo, health.os, versionText());
    chip(band(88, 10).cell(0, 0, 3, 1), 690, "ext4 · fsck");
    chip(band(88, 10).cell(1, 0, 3, 1), 550, L("Tanıla", "Diagnose"));
    chip(band(88, 10).cell(2, 0, 3, 1), Reload, L("Yenile", "Refresh"));
}
void kernels() {
    heading(L("Çekirdek ve kanal", "Kernel and channel"));
    card(band(0, 26), 0, L("Çalışan çekirdek", "Running kernel"),
         versionText() + "   ·   " + slotLabel(), artwork::kernel);
    card(band(29, 26), 0, L("Yerelde bilinen en yeni paket", "Latest known local package"),
         devChannel ? health.latestDev : health.latestStable, artwork::channel);
    choices(band(59, 11), KernelFirst, {"Dev", "Stable"}, !devChannel);
    label(band(71, 10),
          L("Yalnızca yerel paket bilgisi gösterilir.", "Only local package information is shown."),
          17, muted);
    chip(band(82, 12), SlotMenu, L("Sistem yuvaları", "System slots"));
}
#include "grafit_usb.hpp"
void legacyDraw() {
    if (page == Sharing && usbSharingDraw())
        return;
    if (page == Usb) {
        usbDraw();
        return;
    }
    if (page == Reset) {
        heading(t("Reset Linux"));
        card(band(0, 28), KeepFiles, t("Keep my personal files"),
             t("Reinstall Fedora and retain accounts and /home?"), artwork::keepHome);
        card(band(31, 28), KeepSystem, t("Keep the system"),
             t("Delete accounts, personal data and added apps?"), artwork::cleanSystem);
        label(band(64, 16),
              media ? t("USB image detected") : t("Send a signed image or insert a USB drive."), 19,
              muted);
        return;
    }
    if (page == Disk || page == Sharing) {
        heading(t("USB Connection"));
        if (request == Raw) {
            label(band(3, 16), t("WARNING — FULL DISK ACCESS"), 25, red);
            label(band(21, 14), t("System files can be changed or deleted."), 20, red);
            label(band(37, 14), t("You could lose data or prevent Linux from booting."), 20, red);
        } else
            card(band(10, 32), 0, t("Your home folder is shared over MTP"),
                 request == Mtp ? L("Salt okunur", "Read only") : "RW", artwork::mtp);
        if (page == Disk)
            chip(band(66, 15), Accept, t("I understand. Continue"), true);
        return;
    }
    if (page == Confirm) {
        heading(t("Confirm"));
        if(request==ToolReview){
            label(band(1,12), L("Depolama veya sistem değişikliği", "Storage or system change"),20,red,1);
            paragraphs(band(14,31),reviewText,19,fg);
            label(band(45,10),L("Veri kaybı riski. Hedefi denetleyin.","Risk of data loss. Check the target."),17,red,1);
            chip(band(59,13),Accept,L("Cihazda onayla","Confirm on device"),true);
            chip(band(76,13),Back,L("Vazgeç","Cancel"));
            return;
        }
        string_view msg =
            request == KeepFiles    ? t("Reinstall Fedora and retain accounts and /home?")
            : request == KeepSystem ? t("Delete accounts, personal data and added apps?")
            : request == Rescue     ? t("Boot rescue?")
            : request == A          ? t("Boot slot A?")
            : request == B          ? t("Boot slot B?")
                                    : t("Restart now?");
        label(band(13, 20), msg, 23, red, 1);
        chip(band(52, 14), Accept, L("Tamam", "OK"), true);
        chip(band(71, 14), Back, L("Vazgeç", "Cancel"));
        return;
    }
    if (page == IconPage) {
        heading("Uke Recovery");
        auto r = band(1, 74);
        int side = min(r.w, r.h);
        p.picture(8, {r.x + (r.w - side) / 2, r.y, side, side});
        label(band(79, 14), "Uke Recovery    3.11.0", 24, fg, 1);
        return;
    }
    heading("Uke Recovery");
    string_view msg = error == 5   ? t("Reset complete")
                      : error == 6 ? t("USB policy blocks data before login.")
                      : error == 7 ? t("Connect a USB data cable to a PC.")
                      : error == 8 ? t("USB unavailable. Sharing is off.")
                      : error == 9 ? t("Use the built-in touchscreen.")
                      : error == 2 ? t("USB sharing awaits device verification.")
                      : error == 3 ? t("No verified reset image available.")
                      : error == 10 ? (tr ? "Önce şifreli diskin kilidini açın." : "Unlock the encrypted disk first.")
                      : error == 11 ? (tr ? "Fedora bölümü bulunamadı veya bağlanamadı." : "Cannot find or mount Fedora.")
                      : error == 12 ? (tr ? "Sistem saati doğrulanamadı. Fedora’da saati eşitleyin." : "Clock unavailable. Sync time in Fedora.")
                      : error == 13 ? (tr ? "Girişe uygun Fedora yöneticisi bulunamadı." : "No eligible Fedora administrator.")
                      : error == 14 ? (tr ? "CPU modu tüm kümelerde uygulanamadı." : "Could not apply CPU mode to all clusters.")
                      : error      ? t("Operation unavailable. Check boot prerequisites.")
                                   : string_view(info);
    paragraphs(band(17, 38), msg, 22, fg);
    if (error == 7)
        chip(band(55, 13), CodeFirst, "USB-07    QR");
    chip(band(72, 13), Back, L("Tamam", "OK"), true);
}
