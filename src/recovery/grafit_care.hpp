// SPDX-License-Identifier: MIT
#include "grafit_repair.hpp"
int careStatus = 0, fsState = 0;
string careResult;
void careClear() {
    clearCheck();checkGroup=-1;
    careStatus = 0;
    careResult.clear();
}
bool careBack() {
    if(page==Network&&netTab==5&&checkGroup>=0){
        if(!netBusy){if(checkItem<0)checkGroup=-1;clearCheck();}
        return true;
    }
    if (page == Network && netTab == 5 && careStatus) {
        careClear();
        return true;
    }
    return false;
}
void careReply(int code, const string &data) {
    careStatus = code ? 3 : data.starts_with("OK\n") ? 1 : 2;
    careResult = code ? L("İşlem tamamlanamadı. Pil, paket ve disk durumunu kontrol edin.",
                          "Check battery, packages and storage.")
                      : data.substr(data.find('\n') + 1);
}
void careAction(int id) {
    if (page == Health && id == 690) {
        fsState = 0;
        begin(FileAuth, FsCheck);
        return;
    }
    if (page == FsCheck && touchPress) {
        if (id == 691)
            fsState = 1;
        if (id == 692 || (id == 693 && fsState == 1)) {
            int r = b ? action(b, id == 692 ? 75 : 76, nullptr, nullptr) : 9;
            if (!r)
                sessionLive = false;
            fsState = r ? 6 : 2;
        }
        return;
    }
    if (page != Network || netTab != 5 || netBusy || !touchPress)
        return;
    if (id >= 680 && id <= 682) {
        careClear();
        netChoice = 13 + id - 680;
        netSend(netChoice);
    }
    if (id == 683 && careStatus == 2 && netChoice == 15)
        careStatus = 4;
    if (id == 684 && careStatus == 4) {
        netChoice = 16;
        netSend(16);
    }
    if (id == 685 && careStatus == 2 && netChoice <= 14) {
        netChoice = 12;
        netTab = 2;
        careClear();
        go(NetConfirm);
    }
}
void careDraw() {
    if (netBusy) {
        label(band(35, 20), L("Sistem denetleniyor…", "Checking system…"), 25, fg, 1);
        return;
    }
    if(checkGroup>=0){checkDraw();return;}
    if (careStatus) {
        card(band(15, 19), 0,
             careStatus == 1   ? L("Doğrulandı", "Verified")
             : careStatus == 4 ? L("Yerel çekirdeği geri yükle", "Restore local kernel")
                               : L("Kontrol gerekli", "Review required"),
             netChoice >= 15 ? "vmlinuz · RPM · SHA-256" : "CHROOT · DNF5 · RPM",
             netChoice >= 15 ? artwork::kernelRescue : artwork::diagnose);
        paragraphs(band(39, 37),
                   careStatus == 4
                       ? L("Aynı sürümün RPM kaydı ile doğrulanan linux.img içinden vmlinuz geri "
                           "yüklenir. Mevcut dosya saklanır. A/B bölümleri değişmez.",
                           "Restore vmlinuz from the matching RPM-verified linux.img. Retain the "
                           "original. Boot slots stay unchanged.")
                       : careResult,
                   20, fg);
        auto half = [&](int i) { return band(81, 16).cell(i, 0, 2, 1, u(10)); };
        chip(half(0), Back, L("Geri", "Back"));
        if (careStatus == 2 && netChoice <= 14)
            chip(half(1), 685, L("DNF ile onar", "Repair with DNF"), true);
        if (careStatus == 2 && netChoice == 15)
            chip(half(1), 683, L("Kurtarma", "Recovery"), true);
        if (careStatus == 4)
            chip(half(1), 684, L("Geri yükle", "Restore"), true);
        return;
    }
    card(band(15, 18),3150,L("Fedora onarım merkezi","Fedora repair center"),
         L("18 denetim · Önce raporu inceleyin","18 checks · Review the report first"),artwork::wizard,true);
    card(band(36, 18), 680, L("Otomatik tanılama", "Automatic diagnosis"),
         L("Bağımlılıklar ve temel dosyalar", "Dependencies and core files"), artwork::diagnose,
         true);
    card(band(57, 18), 681, L("Dosya bütünlüğü", "File integrity"),
         "RPM · bash, coreutils, rpm, dnf5", artwork::integrity);
    card(band(78, 18), 682, L("Çekirdek kurtarma", "Kernel recovery"),
         "linux.img · vmlinuz · SHA-256", artwork::kernelRescue);
}
void fsDraw() {
    heading(L("Dosya sistemi", "Filesystem"));
    card(band(4, 23), 0, "Fedora · ext4",
         fsState == 2 ? L("İşlem devam ediyor…", "Working…")
                      : L("Çevrimdışı denetim", "Offline check"),
         artwork::fsCheck);
    string msg[] = {L("Fedora birimi ayrılır ve e2fsck ile salt okunur denetlenir.",
                      "Unmount Fedora and run a read-only e2fsck check."),
                    L("e2fsck yalnızca güvenli otomatik düzeltmeleri uygular. İşlem öncesi yedek "
                      "alın. Devam edilsin mi?",
                      "Apply automatic e2fsck fixes. Back up first. Continue?"),
                    L("İşlem bitene kadar gücü kesmeyin.", "Keep power on until completion."),
                    L("Dosya sistemi temiz.", "Filesystem clean."),
                    L("Hatalar düzeltildi.", "Errors corrected."),
                    L("Hatalar bulundu. Yedek aldıktan sonra otomatik onarımı deneyin.",
                      "Errors detected. Back up before trying automatic repair."),
                    L("Denetim tamamlanamadı. Birimi ve pil düzeyini kontrol edin.",
                      "Check failed. Verify volume and battery.")};
    paragraphs(band(33, 35), msg[fsState], 21, fg);
    if (fsState == 0 || fsState == 1) {
        chip(band(78, 16).cell(0, 0, 2, 1, u(10)), fsState ? Back : 692,
             fsState ? L("İptal", "Cancel") : L("Denetle", "Check"), !fsState);
        chip(band(78, 16).cell(1, 0, 2, 1, u(10)), fsState ? 693 : 691,
             fsState ? L("Onayla", "Confirm") : L("Onar", "Repair"));
    } else if (fsState != 2)
        chip(band(78, 16), Back, L("Tamam", "OK"));
}
