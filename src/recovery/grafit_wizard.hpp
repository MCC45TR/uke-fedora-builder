// SPDX-License-Identifier: MIT
// Part of UI. Network's authenticated socket is the only archive broker.
#include "grafit_online.hpp"
int wizardSource = 0;
NetworkRows wizardFiles;
string wizardKey, wizardPath;
vector<string> wizardPlan;
bool wizardFilter = false;
array<int, 5> wizardProfile{};
static constexpr const char *wizardValues[][7] = {{"", "fedora45", "fedora-rawhide", "fedora44"},
                                                  {"", "kde-plasma", "kde-mobile", "gnome"},
                                                  {"", "bash", "fish", "zsh"},
                                                  {"", "ext4", "btrfs", "f2fs", "xfs", "zfs"},
                                                  {"", "singb", "multib", "sbab"}};
void wizardClear() {
    onlineReset();
    wizardSource = 0;
    wizardFiles.clear();
    wizardProfile = {};
    wizardFilter = false;
    wizardPlan.clear();
    wizardPath.clear();
    wizardKey.clear();
}
bool wizardBack() {
    if(onlineBack())return true;
    if (netBusy)
        return netBusy >= 20;
    if (!wizardFilter && wizardPlan.empty())
        return false;
    wizardPlan.clear();
    wizardPath.clear();
    wizardFilter = false;
    wizardKey.clear();
    netMessage.clear();
    netFailed = false;
    return true;
}
vector<int> wizardMatches() {
    auto &rows = wizardSource ? wizardFiles : assets;
    vector<int> matches;
    for (int i = 0; i < int(rows.size()); ++i) {
        const auto &name = rows[i][1];
        bool ok = true;
        for (size_t j = 0; j < wizardProfile.size(); ++j) {
            if (!wizardProfile[j])
                continue;
            string key = string(j ? "-" : "") + wizardValues[j][wizardProfile[j]] + "-";
            if ((j && name.find(key) == string::npos) || (!j && !name.starts_with(key)))
                ok = false;
        }
        if (ok)
            matches.push_back(i);
    }
    return matches;
}
void wizardReply(int op, int code, const string &data) {
    if(op==24){
        onlineResult=code?"E_IPC":data;
        if(!code&&onlineResult=="E_ROOT_ACTIVE"){
            auto block=onlineStorage();
            if(!block.empty())onlineResult=block;else onlineProgress=6;
        }
        return;
    }
    netFailed = code;
    if (code) {
        netMessage =
            data == "space"    ? L("Yeterli boş alan veya pil yok.", "Check space and battery.")
            : data == "exists" ? L("Hedef klasör zaten var.", "Target folder already exists.")
            : op == 21
                ? L("USB için ana ekrandan USB ile açın.", "Open USB from Home first.")
                : L("Arşiv işlemi başarısız. Yeniden deneyin.", "Archive operation failed. Retry.");
        if (op == 23)
            wizardPlan.clear();
        return;
    }
    netMessage.clear();
    if (op == 20 || op == 21) {
        wizardSource = op - 19;
        wizardFiles = parseRows(data, 4);
        netOffset = 0;
    } else if (op == 22) {
        wizardPlan = fields(data, '\t');
        if (wizardPlan.size() < 2 || wizardPlan[1].size() != 64 ||
            (wizardPlan[0] == "ready" && wizardPlan.size() != 6)) {
            wizardPlan.clear();
            netFailed = true;
            netMessage = L("Önizleme alınamadı.", "Preview unavailable.");
        }
    } else if (op == 23)
        wizardPath = data;
}
void wizardAction(int id) {
    if(onlineStep>=0||id==579){onlineAction(id);return;}
    if (netBusy)
        return;
    if (id == 571) {
        wizardBack();
        return;
    }
    if (!wizardPlan.empty()) {
        if (id == 570 && touchPress && wizardPath.empty() && wizardPlan[0] == "ready")
            netSend(23, wizardPlan[1] + ":" + wizardKey);
        return;
    }
    if (wizardFilter) {
        if (id == 572)
            wizardProfile = {};
        if (id >= 573 && id < 578) {
            auto &index = wizardProfile[id - 573];
            if (!wizardValues[id - 573][++index])
                index = 0;
        }
        netOffset = 0;
        return;
    }
    if (id == 563) {
        wizardFilter = true;
        return;
    }
    if (id == 578 && !wizardSource && !netFailed && !netLog.empty() &&
        netLog.front().ends_with(".zip")) {
        const auto &path = netLog.front();
        wizardKey = "D:" + path.substr(path.rfind('/') + 1);
        netSend(22, wizardKey);
        return;
    }
    if ((id >= 560 && id <= 562) || id == 564) {
        if (id != 564 && id - 560 != wizardSource)
            wizardProfile = {};
        if (id != 564)
            wizardSource = id - 560;
        netOffset = 0;
        wizardFiles.clear();
        netLog.clear();
        netMessage.clear();
        netFailed = false;
        if (wizardSource || id == 564 || assets.empty())
            netSend(wizardSource ? 19 + wizardSource : 4);
        return;
    }
    auto matches = wizardMatches();
    if (id == 565)
        netOffset = max(0, netOffset - 3);
    if (id == 566 && netOffset + 3 < int(matches.size()))
        netOffset += 3;
    if (id < 567 || id > 569)
        return;
    int pos = netOffset + id - 567;
    if (pos < 0 || pos >= int(matches.size()))
        return;
    int row = matches[pos];
    if (!wizardSource) {
        netSelected = row;
        netChoice = 5;
        go(NetConfirm);
    } else {
        wizardKey = wizardFiles[row][0];
        netSend(22, wizardKey);
    }
}
void wizardOptions() {
    string labels[] = {L("Sürüm", "Release"), L("Masaüstü", "Desktop"), L("Kabuk", "Shell"),
                       L("Dosya sistemi", "Filesystem"), L("Kurulum", "Layout")};
    label(band(12, 9), L("Değiştirmek için dokunun", "Tap to change a filter"), 17, muted, 1);
    for (int i = 0; i < 5; ++i) {
        auto r = band(22, 60).cell(0, i, 1, 5, u(7));
        label(r.cell(0, 0, 2, 1), labels[i], 18, fg);
        chip(r.cell(1, 0, 2, 1), 573 + i,
             wizardProfile[i] ? string(wizardValues[i][wizardProfile[i]]) : L("Tümü", "Any"),
             wizardProfile[i]);
    }
    auto r = band(85, 13);
    chip(r.cell(0, 0, 2, 1, u(8)), 572, L("Sıfırla", "Reset"));
    chip(r.cell(1, 0, 2, 1, u(8)), 571,
         L("Göster", "Show") + " · " + to_string(wizardMatches().size()), true);
}
void wizardPreview() {
    const string &state = wizardPlan[0];
    bool ready = state == "ready", done = !wizardPath.empty();
    string title = done    ? L("Fastboot çifti hazır", "Fastboot pair prepared")
                   : ready ? L("OpenPGP imzası doğrulandı", "OpenPGP signature verified")
                   : state == "unsigned" ? L("İmza eksik", "Missing signature")
                   : state == "hash" ? L("SHA-256 eşleşti · İmza yok", "SHA-256 matches · Unsigned")
                   : state == "checksum" ? L("SHA-256 uyuşmuyor", "SHA-256 mismatch")
                   : state == "key"      ? L("Güvenilen anahtar yok", "No trusted keyring")
                   : state == "format"   ? L("Desteklenmeyen içerik", "Unsupported payload")
                                         : L("İmza geçersiz", "Invalid signature");
    card(band(13, 18), 0, title, wizardKey.substr(2),
         ready ? artwork::integrity : artwork::imageZip, ready);
    label(band(32, 7), done ? "/var/lib/uke-recovery/downloads/" : "SHA-256", 16, muted, 1);
    for (int i = 0; i < 2; i++)
        label(band(39 + i * 6, 6), wizardPlan[1].substr(i * 32, 32), 16, fg, 1);
    bool details=wizardPlan.size()==6;
    if(details){
        const auto &profile=wizardPlan[2];
        auto split=profile.rfind(" · ");
        label(band(51,7),profile.substr(0,split),17,ready?mint:fg,1);
        if(split!=string::npos)
            label(band(58,6),profile.substr(split+4)+" · "+wizardPlan[3],16,muted,1);
    }
    if (ready) {
        label(band(64, 6),
              wizardPlan[3] + " · " + readableSize(strtoull(wizardPlan[4].c_str(), nullptr, 10)) +
                  "    boot · " + readableSize(strtoull(wizardPlan[5].c_str(), nullptr, 10)),
              17, fg, 1);
        label(band(69, 10),
              done ? L("SHA-256 doğrulandı. Bölümlere yazılmadı.",
                       "SHA-256 verified. No partition writes.")
                   : L("Yalnızca dosyalar hazırlanır. Bölümlere yazılmaz.",
                       "Prepares files only. No partition writes."),
              17, muted, 1);
    } else {
        string help =
            state == "unsigned" || state == "hash"
                ? L("ZIP ile aynı klasöre dosya adı .zip.asc ile biten yayıncı imzasını ekleyin.",
                    "Place the publisher’s matching .zip.asc signature beside the ZIP.")
            : state == "checksum"
                ? L("ZIP dosyası ve .sha256 kaydı eşleşmiyor. Arşivi yeniden alın.",
                    "ZIP and .sha256 do not match. Get a fresh copy.")
            : state == "key" ? L("İmza için sistemde güvenilir bir anahtarlık gerekli.",
                                 "A trusted system keyring is required.") +
                                   "\n/etc/uke-recovery/images.gpg"
            : state == "format" ? L("Uke Fedora manifest.json, SHA256SUMS, boot.img ve linux.img "
                                    "veya userdata.img gerekli.",
                                    "Expected Uke Fedora manifest.json, SHA256SUMS, boot.img and "
                                    "linux.img or userdata.img.")
                                : L("Bu arşiv kullanılamaz. Yayıncı imzasını kontrol edin.",
                                    "Cannot use this archive. Check the publisher signature.");
        if(details)
            label(band(64,6),L("Beyan edilen profil · Doğrulanmadı","Declared profile · Unverified"),16,amber(),1);
        paragraphs(details?band(70,14):band(55,25),help,details?15:17,red);
    }
    int count = ready && !done ? 2 : 1;
    chip(band(83, 14).cell(0, 0, count, 1, u(9)), 571, L("Arşivler", "Archives"));
    if (count == 2)
        chip(band(83, 14).cell(1, 0, 2, 1, u(9)), 570, L("Doğrula ve hazırla", "Verify and stage"),
             true);
}
void wizardDraw() {
    if(onlineStep>=0){onlineDraw();return;}
    if (netBusy) {
        label(band(29, 15),
              netBusy == 22 ? L("İmza ve içerik denetleniyor…", "Checking signature and contents…")
              : netBusy == 23 ? L("Sistem dosyaları hazırlanıyor…", "Preparing system files…")
              : netBusy == 4  ? L("GitHub sürümleri alınıyor…", "Fetching GitHub releases…")
                              : L("Arşivler taranıyor…", "Looking for archives…"),
              21, fg, 1);
        if (netBusy >= 22)
            label(band(49, 11),
                  L("Gücü ve USB bağlantısını koruyun.", "Keep power and USB connected."), 17,
                  muted, 1);
        return;
    }
    if (wizardFilter) {
        wizardOptions();
        return;
    }
    if (!wizardPlan.empty()) {
        wizardPreview();
        return;
    }
    string titles[] = {"GitHub", L("Yerel ZIP", "Local ZIP"), "USB", L("Filtre", "Filters"), L("Çevrimiçi","Online")};
    int gap = u(8);
    for (int i = 0; i < 5; i++)
        chip(band(13, 11).cell(i, 0, 5, 1, gap), i==4?579:560 + i, titles[i],
             i == wizardSource || (i == 3 && wizardProfile != array<int, 5>{}));
    auto matches = wizardMatches();
    auto &rows = wizardSource ? wizardFiles : assets;
    string hint =
        wizardSource == 1 ? L("İndirilenler ve ADB sideload", "Downloads and ADB sideload")
        : wizardSource == 2
            ? L("USB kök klasörü · ZIP + .asc", "USB root directory · ZIP + .asc")
            : L("İndirmeler kaldığı yerden sürer", "Interrupted downloads resume automatically");
    if (netMessage.size())
        hint = netMessage;
    if (!wizardSource && !netFailed && !netLog.empty() && netLog.front().ends_with(".zip"))
        chip(band(25, 8), 578,
             L("SHA-256 doğrulandı · İmzayı denetle", "SHA-256 verified · Check signature"), true);
    else
        label(band(24, 9), hint, 17, netFailed ? red : mint, 1);
    int total = int(matches.size());
    if (!total)
        label(band(44, 13), L("Eşleşen arşiv yok.", "No matching archives."), 18, muted, 1);
    for (int i = 0; i < 3 && netOffset + i < total; i++) {
        auto &a = rows[matches[netOffset + i]];
        string detail = readableSize(strtoull(a[2].c_str(), nullptr, 10)) + "  ·  " +
                        (wizardSource ? (a[3] == "ASC" ? L("İmza mevcut", "Signature present")
                                                       : L("İmza yok", "No signature"))
                                      : a[3]);
        card(band(34, 49).cell(0, i, 1, 3, gap), 567 + i, a[1], detail,
             !wizardSource && a[3].starts_with("Dev") ? artwork::devZip : artwork::imageZip);
    }
    auto nav = band(86, 12);
    chip(nav.cell(0, 0, 3, 1, gap), netOffset ? 565 : 0, "‹  " + L("Önceki", "Previous"));
    chip(nav.cell(1, 0, 3, 1, gap), 564, L("Yenile", "Refresh"));
    chip(nav.cell(2, 0, 3, 1, gap), netOffset + 3 < total ? 566 : 0, L("Sonraki", "Next") + "  ›");
}
