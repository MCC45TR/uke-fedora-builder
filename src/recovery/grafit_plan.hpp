// SPDX-License-Identifier: MIT
// Included inside UI. A manual plan never grants permission to write a disk.
enum PlanPage {
    PMenu = 3000,
    PMap,
    PMixed,
    POptions,
    PReview,
    PGates,
    PSingle,
    PSingleOptions,
    PSingleReview,
    PAB,
    PStock,
    PAdvanced,
    PMaint,
    PPhysical,
    PPart
};
enum PlanAction {
    PRefresh = 3015,
    PPrev,
    PNext,
    PFilter,
    PAttest,
    PPool = 3020,
    PRoot,
    PAndroid,
    PShare,
    PRescue,
    PEsp,
    PBoot,
    PSwap,
    PDigit = 3030,
    PPoint = 3040,
    PErase,
    PEnter,
    PCancel,
    PBinary,
    PDecimal,
    PMebibyte,
    PFull,
    PBase,
    PSlider,
    PDown,
    PUp,
    PChangeRescue,
    PChangeEsp,
    PChangeBoot,
    PChangeSwap,
    PPick = 3060,
    PInspect = 3080,
    PConfirm,
    PCommit,
    PUndo,
    PLetter = 3100
};
struct PlanState {
    PlanPage screen = PMenu, previous = PMenu;
    grafit::Sizes dual, single;
    bool local = false, backup = false, dataOnly = false;
    int offset = 0, selected = -1;
    grafit::Amount observed = 0;
    vector<size_t> rows;
    int field = 0, sliderX = 0, sliderW = 0;
    grafit::Unit unit = grafit::Unit::GiB, entryUnit = grafit::Unit::GiB;
    string input;
    bool invalid = false;
    grafit::disk::Review review;
    bool checked = false, confirming = false;
    string consent;
    grafit::disk::Mode mode() const {
        using grafit::disk::Mode;
        if (previous == PReview)
            return Mode::Dual;
        if (previous == PSingleReview && single.extras(true))
            return Mode::Single;
        if (previous == PStock)
            return Mode::Stock;
        return Mode::Invalid;
    }
    void revoke() {
        review = {};
        checked = confirming = backup = false;
        consent.clear();
    }
    bool solo() const {
        return screen == PSingle || screen == PSingleOptions || screen == PSingleReview;
    }
    grafit::Sizes &sizes() { return solo() ? single : dual; }
} plan;

void planReset() { plan = {}; }
static constexpr int pageRows = 7;
static bool managedRole(string_view role) {
    static constexpr string_view roles[]{
        "userdata", "linux", "uke_boot_state", "fedora_rescue", "esp", "linux_boot", "linux_swap"};
    return std::find(std::begin(roles), std::end(roles), role) != std::end(roles);
}
void fillPhysical() {
    plan.rows.clear();
    plan.offset = 0;
    plan.selected = -1;
    for (size_t n = 0; n < installation.partitions.size(); n++)
        if (!plan.dataOnly || managedRole(installation.partitions[n].name))
            plan.rows.push_back(n);
}
void openLayout() {
    if (b)
        installation = grafit::installation(false);
    plan.local = access("/etc/uke-provision.pem", F_OK) != 0;
    if (b && plan.local)
        plan.observed = grafit::disk::measuredPool(false);
    if (!plan.observed && installation.valid)
        plan.observed = installation.pool / grafit::MiB;
    plan.dual.pool = plan.single.pool = plan.observed;
    if (plan.dual.pool >= 104 * grafit::GiB + 4) {
        auto root = installation.kind == grafit::InstallKind::Mixed
                        ? installation.linuxBytes / grafit::MiB
                        : 128 * grafit::GiB;
        plan.dual.root =
            clamp(root, 40 * grafit::GiB, plan.dual.available(false) - 64 * grafit::GiB);
    }
    fillPhysical();
}
void planBack() {
    if (plan.confirming) {
        plan.revoke();
        dirty = true;
        return;
    }
    plan.revoke();
    if (plan.field) {
        plan.field = 0;
        plan.input.clear();
    } else {
        switch (plan.screen) {
        case PMenu:
            plan.screen = PMap;
            break;
        case PMap:
            go(Home);
            break;
        case PReview:
        case POptions:
        case PAdvanced:
            plan.screen = PMixed;
            break;
        case PSingleOptions:
        case PSingleReview:
            plan.screen = PSingle;
            break;
        case PPart:
            plan.screen = PPhysical;
            break;
        case PPhysical:
        case PMaint:
            plan.screen = PMap;
            break;
        case PGates:
            plan.screen = plan.previous;
            break;
        default:
            plan.screen = PMenu;
            break;
        }
    }
    dirty = true;
}
bool planAccept() {
    using namespace grafit;
    auto &s = plan.sizes();
    if (plan.field == PShare) {
        string value = plan.input;
        size_t point = value.find('.');
        if (point != string::npos) {
            if (value.size() - point > 3)
                return false;
            value.erase(point, 1);
            value.resize(point + 2, '0');
        } else
            value += "00";
        return s.setShare(parseSize(value, Unit::MiB));
    }
    Amount minimum = 0;
    if (plan.field == PBoot || plan.field == PEsp)
        minimum = bootMinBytes;
    if (plan.field == PRoot)
        minimum = 40 * GiB * MiB;
    if (plan.field == PAndroid)
        minimum = 64 * GiB * MiB;
    if (plan.field == PSwap)
        minimum = GiB * MiB;
    if (plan.field == PRescue)
        minimum = MiB;
    Amount amount = parseSize(plan.input, plan.entryUnit, plan.field == PPool, minimum);
    if (!amount)
        return false;
    switch (plan.field) {
    case PPool:
        s.pool = amount;
        if (!plan.solo() && s.available(false) >= 104 * GiB)
            s.root = clamp(s.root, 40 * GiB, s.available(false) - 64 * GiB);
        break;
    case PRoot:
        s.root = amount;
        break;
    case PAndroid:
        if (amount >= s.available(false))
            return false;
        s.root = s.available(false) - amount;
        break;
    case PRescue:
        if (!s.full)
            return false;
        s.rescue = amount;
        break;
    case PEsp:
        if (!s.full || amount > 4 * GiB)
            return false;
        s.esp = amount;
        break;
    case PBoot:
        if (!s.full)
            return false;
        s.boot = amount;
        break;
    case PSwap:
        s.swap = amount;
        break;
    default:
        return false;
    }
    return true;
}
static constexpr string_view consentKeys = "ADEFLO RSTU";
bool planPress(int id) {
    if (id < PMenu || id >= PLetter + int(consentKeys.size()))
        return false;
    dirty = true;
    if (id == PAttest) {
        if (plan.local && plan.screen == PGates && !plan.checked && touchPress && authenticated())
            plan.backup = !plan.backup;
        return true;
    }
    if (id == PRefresh && plan.screen == PMap) {
        planReset();
        openLayout();
        plan.screen = PMap;
        return true;
    }
    if (plan.screen == PPhysical) {
        if (id == PFilter) {
            plan.dataOnly = !plan.dataOnly;
            fillPhysical();
        }
        if (id == PPrev)
            plan.offset = max(0, plan.offset - pageRows);
        if (id == PNext && plan.offset + pageRows < int(plan.rows.size()))
            plan.offset += pageRows;
        if (id >= PPick && id < PPick + pageRows &&
            plan.offset + id - PPick < int(plan.rows.size())) {
            plan.selected = int(plan.rows[plan.offset + id - PPick]);
            plan.screen = PPart;
        }
        return true;
    }
    if (id >= PInspect) {
        using namespace grafit::disk;
        if (plan.screen != PGates || !touchPress || !authenticated() ||
            plan.mode() == Mode::Invalid)
            return true;
        auto handoff = [this](int op) {
            return b && touchPress && action(b, op, nullptr, nullptr) == 0;
        };
        const auto mode = plan.mode();
        const auto &layout = mode == Mode::Single ? plan.single : plan.dual;
        if ((plan.local && !plan.backup))
            return true;
        auto check = [&](const Review *previous = nullptr, string_view phraseText = {}) {
            return plan.local ? inspectLocalWith(handoff, false, mode, layout, plan.backup,
                                                 previous, phraseText)
                              : inspectWith(handoff, false, mode, layout, previous, phraseText);
        };
        if (id == PInspect && !plan.confirming && plan.review.step != Step::Done &&
            plan.review.step != Step::Write) {
            plan.review = check();
            plan.checked = true;
        } else if (plan.review.step == Step::Ready) {
            if (id == PConfirm)
                plan.confirming = true;
            if (!plan.confirming)
                return true;
            if (id >= PLetter && plan.consent.size() < phrase(mode).size())
                plan.consent += consentKeys[id - PLetter];
            if (id == PUndo && !plan.consent.empty())
                plan.consent.pop_back();
            if (id == PCommit && plan.consent == phrase(mode)) {
                plan.review = check(&plan.review, plan.consent);
                plan.confirming = false;
                plan.consent.clear();
            }
        }
        return true;
    }
    plan.revoke();
    auto &s = plan.sizes();
    if (plan.field) {
        plan.invalid = false;
        if (id >= PDigit && id < PDigit + 10 && plan.input.size() < 14)
            plan.input += char('0' + id - PDigit);
        if (id == PPoint && plan.input.size() < 14 && plan.input.find('.') == string::npos)
            plan.input += '.';
        if (id == PErase && !plan.input.empty())
            plan.input.pop_back();
        if (id == PEnter)
            plan.invalid = !planAccept();
        if (id == PCancel || (id == PEnter && !plan.invalid))
            planBack();
        if (id == PBinary)
            plan.entryUnit = grafit::Unit::GiB;
        if (id == PDecimal)
            plan.entryUnit = grafit::Unit::GB;
        if (id == PMebibyte)
            plan.entryUnit = grafit::Unit::MiB;
    } else if (id <= PPhysical) {
        if (id == PGates && plan.screen != PGates)
            plan.previous = plan.screen;
        if (id == PPhysical)
            fillPhysical();
        plan.screen = PlanPage(id);
    } else if (id >= PPool && id <= PSwap) {
        if (!s.full && id >= PRescue && id <= PBoot)
            return true;
        plan.field = id;
        plan.entryUnit = id == PRescue ? grafit::Unit::MiB : plan.unit;
        plan.input.clear();
        plan.invalid = false;
    } else if (id == PBinary || id == PDecimal) {
        plan.unit = id == PBinary ? grafit::Unit::GiB : grafit::Unit::GB;
    } else if (id == PFull)
        s.full = true;
    else if (id == PBase)
        s.rootOnly();
    else if (id >= PChangeRescue && id <= PChangeSwap) {
        if (!s.full && id != PChangeSwap)
            return true;
        if (id == PChangeRescue) {
            if (!s.rescue)
                return planPress(PRescue);
            s.rescue = 0;
        }
        if (id == PChangeEsp)
            s.esp = s.esp ? 0 : 1024;
        if (id == PChangeBoot)
            s.boot = s.boot ? 0 : 2048;
        if (id == PChangeSwap)
            s.swap = s.swap ? 0 : 8192;
    } else if (id == PSlider || id == PDown || id == PUp) {
        using namespace grafit;
        if (s.available(false) >= 104 * GiB) {
            const Amount low = 40 * GiB, high = s.available(false) - 64 * GiB;
            if (id == PSlider && tapX >= 0 && plan.sliderW > 0)
                s.root =
                    low + (high - low) * clamp(tapX - plan.sliderX, 0, plan.sliderW) / plan.sliderW;
            else if (id == PSlider)
                return planPress(PShare);
            else if (id == PDown)
                s.root = clamp(s.root > GiB ? s.root - GiB : 0, low, high);
            else
                s.root = clamp(s.root + GiB, low, high);
        }
    }
    return true;
}

string planNumber(grafit::Amount amount) {
    if (amount < 1024 || plan.unit == grafit::Unit::MiB)
        return to_string(amount) + " MiB";
    char text[48];
    const bool binary = plan.unit == grafit::Unit::GiB;
    snprintf(text, sizeof(text), "%.3f", binary ? amount / 1024. : amount * 0.001048576);
    string result(text);
    while (result.ends_with('0'))
        result.pop_back();
    if (result.ends_with('.'))
        result.pop_back();
    if (tr)
        replace(result.begin(), result.end(), '.', ',');
    return result + (binary ? " GiB" : " GB");
}
string planNotice() {
    using grafit::Problem;
    switch (plan.sizes().review(plan.solo())) {
    case Problem::NoPool:
        return L("Önizleme için özgün userdata boyutunu girin.",
                 "Enter the original userdata capacity to preview.");
    case Problem::TooSmall:
        return L("Alan yetersiz. Kapasiteyi ve ek bölümleri denetleyin.",
                 "Insufficient space. Check capacity and optional partitions.");
    case Problem::Options:
        return L("Ek bölüm boyutu geçersiz.", "Invalid optional size.");
    case Problem::Android:
        return L("Android için en az 64 GiB bırakın.", "Leave at least 64 GiB for Android.");
    case Problem::Fedora:
        return L("Fedora için en az 40 GiB ayırın.", "Reserve at least 40 GiB for Fedora.");
    case Problem::StockCollision:
        return L("Stok userdata boyutuyla çakışıyor. Payı değiştirin.",
                 "Stock userdata size conflict. Adjust the split.");
    default:
        return L("Bölüm planı · 1 MiB hizalama", "Partition plan · 1 MiB alignment");
    }
}
void planEntry() {
    string title;
    switch (plan.field) {
    case PPool:
        title = L("Özgün userdata kapasitesi", "Original userdata capacity");
        break;
    case PShare:
        title = L("Fedora payı (%)", "Fedora share (%)");
        break;
    case PRoot:
        title = L("Fedora · En az 40 GiB", "Fedora · At least 40 GiB");
        break;
    case PAndroid:
        title = L("Android · En az 64 GiB", "Android · At least 64 GiB");
        break;
    case PEsp:
        title = "ESP · 512 MB – 4 GiB";
        break;
    case PBoot:
        title = L("/boot · En az 512 MB", "/boot · At least 512 MB");
        break;
    case PSwap:
        title = L("Takas · En az 1 GiB", "Swap · At least 1 GiB");
        break;
    default:
        title = L("Rescue imajının boyutu", "Rescue image size");
        break;
    }
    heading(title);
    Rect area = content();
    const int gap = u(9);
    auto at = [&](int x, int y, int cols = 3) { return area.cell(x, y, cols, 7, gap); };
    string display = plan.input;
    if (tr)
        replace(display.begin(), display.end(), '.', ',');
    auto field = at(0, 0, 1);
    panel(field, cell);
    label(field, display.empty() ? "—" : display, 27, fg, 1);
    if (plan.invalid)
        label(at(0, 1, 1),
              L("Geçersiz değer. Boyutu denetleyin.", "Invalid value. Check the size."), 18, red,
              1);
    else if (plan.field == PShare)
        label(at(0, 1, 1), L("Ek bölümler hariç · %0 – 100", "Excludes extras · 0 – 100%"), 18,
              muted, 1);
    else {
        chip(at(0, 1), PBinary, "GiB", plan.entryUnit == grafit::Unit::GiB);
        chip(at(1, 1), PDecimal, "GB", plan.entryUnit == grafit::Unit::GB);
        chip(at(2, 1), PMebibyte, "MiB", plan.entryUnit == grafit::Unit::MiB);
    }
    for (int i = 0; i < 9; ++i)
        chip(at(i % 3, 2 + i / 3), PDigit + i + 1, to_string(i + 1));
    chip(at(0, 5), PPoint, tr ? "," : ".");
    chip(at(1, 5), PDigit, "0");
    chip(at(2, 5), PErase, L("Sil", "Erase"));
    chip(at(0, 6, 2), PCancel, L("Vazgeç", "Cancel"));
    chip(at(1, 6, 2), PEnter, L("Önizle", "Preview"), true);
}
struct PlanSegment {
    string name;
    grafit::Amount amount;
    Color ink;
};
vector<PlanSegment> planSegments() {
    auto &s = plan.sizes();
    vector<PlanSegment> rows;
    if (!plan.solo()) {
        rows.push_back({"userdata · Android", s.android(), 0x89d7b4});
        rows.push_back({"uke_boot_state · " + L("ham", "raw"), 4, 0xb8adef});
    }
    if (s.rescue)
        rows.push_back({"fedora_rescue", s.rescue, 0xffc575});
    if (s.esp)
        rows.push_back({"esp · FAT32", s.esp, 0xb8adef});
    if (s.boot)
        rows.push_back({"linux_boot · ext4", s.boot, muted});
    rows.push_back(
        {plan.solo() && !s.extras(true) ? "userdata · Fedora ext4" : "linux · Fedora ext4",
         s.fedora(plan.solo()), 0xffac78});
    if (s.swap)
        rows.push_back({"linux_swap", s.swap, 0xffc575});
    return rows;
}
void planBar(Rect area) {
    auto &s = plan.sizes();
    auto problem = s.review(plan.solo());
    if (problem != grafit::Problem::None) {
        panel(area, cell);
        label(area, planNotice(), 17, problem == grafit::Problem::NoPool ? muted : red, 1);
        return;
    }
    int x = area.x;
    grafit::Amount end = 0;
    const auto rows = planSegments();
    int remaining = int(rows.size());
    for (auto &row : rows) {
        end += row.amount;
        const int right = min(area.x + area.w - (--remaining) * 3,
                              max(x + 3, area.x + int(end * area.w / s.pool)));
        p.box(x, area.y, right - x - 1, area.h, row.ink);
        if (right - x > u(200)) {
            string name = row.name == "userdata · Android"          ? "Android"
                          : row.name.find("Fedora") != string::npos ? "Fedora"
                                                                    : row.name;
            label({x, area.y, right - x, area.h}, name + " · " + planNumber(row.amount), 17,
                  0x17191c, 1);
        }
        x = right;
    }
}
void planSplit(Rect area) {
    using namespace grafit;
    auto &s = plan.sizes();
    bool solo = plan.solo();
    int gap = u(10);
    auto at = [&](int y, int x = 0, int n = 1) { return area.cell(x, y, n, 6, gap); };
    auto capacity = at(0);
    int width = min(capacity.w / 5, u(96));
    chip({capacity.x, capacity.y, capacity.w - 2 * width - 2 * gap, capacity.h}, PPool,
         (plan.observed && s.pool == plan.observed ? L("Algılanan", "Detected")
                                                   : L("Elle gir", "Manual")) +
             " · " + (s.pool ? planNumber(s.pool) : L("Kapasite", "Capacity")),
         true);
    chip({capacity.x + capacity.w - 2 * width - gap, capacity.y, width, capacity.h}, PBinary, "GiB",
         plan.unit == Unit::GiB);
    chip({capacity.x + capacity.w - width, capacity.y, width, capacity.h}, PDecimal, "GB",
         plan.unit == Unit::GB);
    planBar(at(1));
    if (solo) {
        label(at(2),
              L("Android verisi ve çoklu açılış kaydı ayrılmaz.",
                "No Android data or shared boot state."),
              19, fg, 1);
        label(at(3),
              L("Ek bölümlerden kalan alanın tamamı Fedora'ya gider.",
                "Fedora uses all space left after extras."),
              18, muted, 1);
        label(at(4),
              L("Salt okunur · Mevcut dosyalar değişmez.",
                "Read only · Existing files remain unchanged."),
              17, muted, 1);
        chip(at(5, 0, 2), PSingleOptions, L("Ek bölümler", "Extras"));
        chip(at(5, 1, 2), PSingleReview, L("Düzeni incele", "Review"), true);
        return;
    }
    chip(at(2, 0, 2), PAndroid,
         "Android · " + (s.pool ? planNumber(s.android()) : L("En az 64 GiB", "At least 64 GiB")));
    chip(at(2, 1, 2), PRoot, "Fedora · " + planNumber(s.root));
    const Amount avail = s.available(false);
    if (avail >= 104 * GiB) {
        auto slider = at(3);
        const int knob = u(10);
        Rect left{slider.x, slider.y, width, slider.h};
        Rect right{slider.x + slider.w - width, slider.y, width, slider.h};
        chip(left, PDown, "−");
        chip(right, PUp, "+");
        plan.sliderX = left.x + width + 2 * gap;
        plan.sliderW = slider.w - 2 * width - 4 * gap;
        const Amount span = avail - 104 * GiB;
        int offset = int((clamp(s.root, 40 * GiB, avail - 64 * GiB) - 40 * GiB) * plan.sliderW /
                         max(Amount(1), span));
        int cy = slider.y + slider.h / 2;
        p.box(plan.sliderX, cy - u(3), plan.sliderW, u(6), rule);
        p.box(plan.sliderX, cy - u(3), offset, u(6), 0xffac78);
        p.box(plan.sliderX + offset - knob, cy - knob, 2 * knob, 2 * knob, 0xffac78);
        hit({plan.sliderX - gap, slider.y, plan.sliderW + 2 * gap, slider.h}, PSlider);
    } else
        label(at(3), L("Alt sınırlar", "Minimums") + " · Android 64 GiB   ·   Fedora 40 GiB", 18,
              muted, 1);
    string share = "—";
    if (avail && s.root <= avail) {
        auto points = (s.root * 10000 + avail / 2) / avail;
        share = to_string(points / 100) + (tr ? "," : ".") +
                to_string(100 + points % 100).substr(1) + "%";
    }
    chip(at(4, 0, 2), PShare, L("Fedora payı", "Fedora share") + " · " + share);
    label(at(4, 1, 2), L("Ek alan", "Extras") + " · " + planNumber(s.extras(false)), 17, muted, 1);
    chip(at(5, 0, 3), POptions, L("Ek bölümler", "Extras"));
    chip(at(5, 1, 3), PAdvanced, L("Gelişmiş", "Advanced"));
    chip(at(5, 2, 3), PReview, L("Önce ve sonra", "Review"), true);
}
void planOptions(Rect area) {
    auto &s = plan.sizes();
    int gap = u(8);
    auto at = [&](int y, int x = 0, int n = 1) { return area.cell(x, y, n, 7, gap); };
    chip(at(0, 0, 2), PFull, L("Tam ZIP varsayımı", "Assume full ZIP"), s.full);
    chip(at(0, 1, 2), PBase, L("Yalnızca kök", "Root only"), !s.full);
    label(at(1),
          plan.solo() ? L("LinuxOnly · Seçici yok", "LinuxOnly · No selector")
                      : L("Açılış durumu · 4 MiB zorunlu", "Boot state · 4 MiB required"),
          17, muted, 1);
    auto option = [&](int i, string name, grafit::Amount amount) {
        Rect box = at(2 + i);
        bool enabled = s.full || i == 3;
        int w = box.w / 3;
        Rect title{box.x, box.y, box.w - w - gap, box.h};
        Rect edit{box.x + box.w - w, box.y, w, box.h};
        if (enabled) {
            chip(title, PChangeRescue + i, (amount ? "−  " : "+  ") + name, amount != 0);
            chip(edit, PRescue + i, amount ? planNumber(amount) : L("Boyut gir", "Set size"));
        } else {
            label(title, name, 17, muted, 1);
            label(edit, L("İmaj yok", "No image"), 17, muted, 1);
        }
    };
    option(0, "Fedora Rescue", s.rescue);
    option(1, "ESP · FAT32", s.esp);
    option(2, "/boot · ext4", s.boot);
    option(3, L("Takas alanı", "Swap"), s.swap);
    label(at(6, 0, 2), L("Toplam", "Total") + " · " + planNumber(s.extras(plan.solo())), 17, fg, 1);
    chip(at(6, 1, 2), plan.solo() ? PSingleReview : PMixed,
         plan.solo() ? L("İncele", "Review") : L("Dağılıma dön", "Back to split"), true);
}
void planSummary(Rect area) {
    auto &s = plan.sizes();
    bool solo = plan.solo();
    int gap = u(10);
    const bool valid = s.review(solo) == grafit::Problem::None;
    Rect top{area.x, area.y, area.w, area.h * 5 / 7};
    Rect table = top;
    const bool sideBySide = W > H && !solo && valid;
    if (sideBySide) {
        top = top.cell(0, 0, 2, 1, gap);
        table = table.cell(1, 0, 2, 1, gap);
    } else {
        top.h = solo || !valid ? area.h / 7 : area.h / 5;
        table.y += top.h + gap;
        table.h -= top.h + gap;
    }
    if (!solo && valid) {
        const int n = sideBySide ? 6 : 2;
        Rect before = top.cell(0, sideBySide ? 1 : 0, 1, n, gap);
        if (sideBySide)
            label(top.cell(0, 0, 1, n, gap),
                  L("Önce · ", "Before · ") + (plan.observed == s.pool
                                                   ? string(t(installation.label(false)))
                                                   : L("Elle girilen alan", "Manual capacity")),
                  20, fg);
        panel(before, alt);
        label(before,
              L("Alan · ", "Space · ") + planNumber(s.pool) + " · " +
                  to_string(s.pool * grafit::MiB) + " B",
              16, fg, 1);
        if (sideBySide)
            label(top.cell(0, 2, 1, n, gap),
                  L("Sonra · Android + Fedora", "After · Android + Fedora"), 20, fg);
        planBar(top.cell(0, sideBySide ? 3 : 1, 1, n, gap));
        if (sideBySide) {
            label(top.cell(0, 4, 1, n, gap),
                  L("Hizalama 1 MiB · super Android'e ayrılır.",
                    "1 MiB alignment · super stays with Android."),
                  17, muted);
            label(top.cell(0, 5, 1, n, gap),
                  L("Özgün GPT dosyaları kurtarmaz.", "The original GPT cannot restore files."), 17,
                  muted);
        }
    } else
        planBar(top);
    if (valid) {
        auto rows = planSegments();
        for (int i = 0; i < int(rows.size()); ++i) {
            auto &entry = rows[i];
            Rect r = table.cell(0, i, 1, int(rows.size()), u(3));
            p.box(r.x, r.y + r.h / 4, u(6), r.h / 2, entry.ink);
            label({r.x + u(14), r.y, r.w / 2 - u(14), r.h}, entry.name, 17, fg);
            label(r.cell(1, 0, 2, 1, 0),
                  planNumber(entry.amount) + " · " + to_string(entry.amount * grafit::MiB) + " B",
                  16, muted, 2);
        }
    } else {
        card(table, solo ? PSingle : PMixed, L("Kapasiteyi düzenle", "Adjust capacity"),
             L("Doğrulanmış bir GPT yok.", "No verified GPT."), artwork::partitionMap);
    }
    label(area.cell(0, 5, 1, 7, 0),
          L("GPT değişikliği verileri silebilir. Dosya sistemleri taşınmaz.",
            "GPT changes can erase data. Filesystems are not moved."),
          17, red, 1);
    chip(area.cell(0, 6, 2, 7, gap), solo ? PSingleOptions : PMixed, L("Düzenle", "Edit"));
    chip(area.cell(1, 6, 2, 7, gap), valid ? PGates : 0, L("Fiziksel bölümleme", "Partition disk"),
         valid);
}
string readableSize(uint64_t bytes) {
    if (!bytes)
        return "—";
    if (bytes % grafit::MiB == 0)
        return planNumber(bytes / grafit::MiB);
    if (bytes < grafit::MiB)
        return to_string(bytes / 1024) + " KiB";
    char text[40];
    snprintf(text, sizeof(text), "%.3f GiB", double(bytes) / (grafit::MiB * grafit::GiB));
    string value = text;
    if (tr)
        replace(value.begin(), value.end(), '.', ',');
    return value;
}
void drawPhysical(Rect area) {
    const int gap = u(7);
    const int count = int(plan.rows.size());
    auto at = [&](int i) { return area.cell(0, i, 1, pageRows + 2, gap); };
    chip(at(0).cell(0, 0, 2, 1, gap), PFilter,
         plan.dataOnly ? L("Veri alanı", "Data partitions") : L("Tüm bölümler", "All partitions"),
         true);
    label(at(0).cell(1, 0, 2, 1, gap), string(t(installation.label(false))) + "   ·   " + to_string(count), 19,
          muted, 2);
    for (int index = 0; index < pageRows && plan.offset + index < count; index++) {
        const auto &part = installation.partitions[plan.rows[plan.offset + index]];
        auto item = at(index + 1);
        const bool isRoot = installation.fedora && part.name == installation.root;
        panel(item, isRoot ? mix(cell, blue, 26) : cell);
        hit(item, PPick + index);
        item = item.pad(u(12), 0);
        int cut = item.w * 52 / 100;
        label({item.x, item.y, cut, item.h}, part.name + (isRoot ? "   /" : ""), 18,
              isRoot ? blue : fg);
        label({item.x + cut, item.y, item.w - cut, item.h},
              part.device + "  ·  " + readableSize(part.size) + "  ›", 17, muted, 2);
    }
    if (!count)
        label(at(4), L("Bu görünümde bölüm yok.", "No partitions in this view."), 18, muted, 1);
    auto pager = at(pageRows + 1);
    chip(pager.cell(0, 0, 3, 1, gap), plan.offset ? PPrev : 0, L("Önceki", "Previous"));
    label(pager.cell(1, 0, 3, 1, gap),
          to_string(plan.offset / pageRows + 1) + " / " +
              to_string(max(1, (count + pageRows - 1) / pageRows)),
          18, fg, 1);
    chip(pager.cell(2, 0, 3, 1, gap), plan.offset + pageRows < count ? PNext : 0,
         L("Sonraki", "Next"));
}
void planDraw() {
    if (plan.field) {
        planEntry();
        return;
    }
    const string titles[]{L("Yeniden bölümleme", "Partitioning"),
                          L("Mevcut düzen", "Current layout"),
                          L("Alan dağılımı", "Space allocation"),
                          L("Ek bölümler", "Optional partitions"),
                          L("Önce ve sonra", "Before and after"),
                          L("Güvenlik denetimleri", "Safety checks"),
                          "LinuxOnly",
                          L("LinuxOnly · Ek bölümler", "LinuxOnly · Optional partitions"),
                          L("LinuxOnly özeti", "LinuxOnly summary"),
                          "LinuxOnlyAB",
                          L("Stok düzene dönüş", "Restore stock layout"),
                          L("Gelişmiş roller", "Advanced roles"),
                          L("Mevcut çift açılış", "Existing dual boot"),
                          L("Fiziksel bölümler", "Physical partitions"),
                          L("Bölüm ayrıntıları", "Partition details")};
    static_assert(std::size(titles) == PPart - PMenu + 1);
    assert(plan.screen >= PMenu && plan.screen <= PPart);
    heading(titles[plan.screen - PMenu]);
    Rect area = content();
    int gap = u(12);
    auto row = [&](int i, int n = 4) { return area.cell(0, i, 1, n, gap); };
    auto pairRow = [&](int i, string_view key, string_view value) {
        Rect list{area.x, area.y, area.w, area.h * 4 / 6};
        if (W <= H)
            rowInfo(list.cell(0, i, 1, 8, gap), key, value);
        else {
            Rect col = list.cell(i / 4, 0, 2, 1, u(40));
            rowInfo(col.cell(0, i % 4, 1, 4, gap), key, value);
        }
    };
    auto checks = [&](int i) { chip(row(i), PGates, L("Güvenlik denetimleri", "Safety checks")); };
    switch (plan.screen) {
    case PMenu: {
        int h = min(area.h / 6, u(78));
        Rect top{area.x, area.y, area.w, h};
        label(top.cell(0, 0, 2, 1, gap), string(t(installation.label(false))), 22, fg);
        chip(top.cell(1, 0, 2, 1, gap), PMap, L("Mevcut düzen", "Current layout"));
        Rect tiles{area.x, area.y + h + gap, area.w, area.h - 2 * h - 2 * gap};
        illustratedTile(tiles.cell(0, 0, 2, 2, gap), PMixed, "Fedora + Android",
                        L("İki sistem için alan ayır.", "Allocate space to both systems."),
                        artwork::mixedLayout, installation.kind == grafit::InstallKind::Mixed);
        illustratedTile(tiles.cell(1, 0, 2, 2, gap), PSingle, L("Yalnızca Fedora", "Fedora only"),
                        L("Ek bölüm seçmezsen userdata bölünmez.", "No split without extra partitions."), artwork::singleLayout,
                        installation.kind == grafit::InstallKind::LinuxOnly ||
                            installation.kind == grafit::InstallKind::LinuxCustom);
        illustratedTile(tiles.cell(0, 1, 2, 2, gap), PAB, L("İki Fedora kopyası", "Two Fedora copies"),
                        L("Planlanıyor · yalnızca bilgi", "Planned · information only"), artwork::twinLayout);
        illustratedTile(tiles.cell(1, 1, 2, 2, gap), PStock, L("Stok düzene dön", "Restore stock"),
                        L("Özgün bölüm tablosu.", "Original partition table."),
                        artwork::factoryLayout);
        Rect bottomRow{area.x, area.y + area.h - h, area.w, h};
        label(bottomRow.cell(0, 0, 2, 1, gap),
              plan.observed ? L("Veri alanı · ", "Data · ") + planNumber(plan.observed)
                            : L("Kapasite bilinmiyor", "Capacity unknown"),
              18, muted);
        chip(bottomRow.cell(1, 0, 2, 1, gap), PPhysical,
             L("Fiziksel bölümler", "Physical partitions"));
        break;
    }
    case PMap: {
        auto &i = installation;
        card(row(0, 5), 0, string(t(i.label(false))),
             i.verified ? L("Fedora kökü doğrulandı", "Fedora root verified")
                        : L("Kök doğrulanamadı", "Root unverified"),
             6, i.verified);
        Rect summary{area.x, area.y + area.h / 5, area.w, area.h * 3 / 5 - gap};
        auto stat = [&](int j, string title, string value) {
            Rect col = vertical ? summary : summary.cell(j / 3, 0, 2, 1, u(32));
            rowInfo(col.cell(0, vertical ? j : j % 3, 1, vertical ? 6 : 3, gap), title, value);
        };
        stat(0, L("Fedora kökü", "Fedora root"), i.fedora ? i.root : "—");
        stat(1, L("Veri alanı", "Data allocation"), readableSize(i.pool));
        stat(2, L("Linux alanı", "Linux space"), readableSize(i.linuxBytes));
        stat(3, i.lun.empty() ? "UFS" : "UFS · " + i.lun, readableSize(i.capacity));
        stat(4, L("Açılış yuvaları", "Boot slots"), i.bootAB ? "A + B" : "—");
        stat(5, L("Kurtarma yuvaları", "Recovery slots"), i.recoveryAB ? "A + B" : "—");
        chip(row(4, 5).cell(0, 0, 3, 1, gap), PRefresh, L("Yenile", "Refresh"));
        chip(row(4, 5).cell(2, 0, 3, 1, gap), PMenu, L("Yeni düzeni planla", "Plan new layout"), true);
        chip(row(4, 5).cell(1, 0, 3, 1, gap), PPhysical,
             L("Bölümler", "Partitions") + " · " + to_string(i.partitions.size()));
        break;
    }
    case PPhysical:
        drawPhysical(area);
        break;
    case PPart: {
        if (plan.selected < 0 || size_t(plan.selected) >= installation.partitions.size()) {
            chip(row(1), PPhysical, L("Bölümleri göster", "Show partitions"));
            break;
        }
        auto &part = installation.partitions[plan.selected];
        bool managed = managedRole(part.name) && part.lun == installation.lun;
        card(row(0, 5), 0, part.name,
             "/dev/" + part.device + "   ·   UFS " + to_string(part.lunNumber),
             artwork::partitionMap, true);
        rowInfo(row(2, 8), L("Boyut", "Size"), readableSize(part.size));
        rowInfo(row(3, 8), L("Başlangıç", "Start"), to_string(part.start) + " B");
        rowInfo(row(4, 8), L("Son bayt", "Last byte"),
                to_string(part.start + part.size - 1) + " B");
        rowInfo(row(5, 8), L("Aygıt", "Device"), part.dev);
        label(row(6, 8),
              managed ? L("Düzen değişikliği tüm veri alanını etkiler.",
                          "Layout changes affect the entire data area.")
                      : L("Korumalı bölüm · Düzenlenemez", "Protected partition · Cannot edit"),
              17, managed ? blue : muted, 1);
        if (managed) {
            chip(row(7, 8).cell(0, 0, 2, 1, gap), PSingle, "LinuxOnly");
            chip(row(7, 8).cell(1, 0, 2, 1, gap), PMixed, "Linux + Android");
        } else
            chip(row(7, 8), Back, L("Bölümlere dön", "Back to partitions"));
        break;
    }
    case PMixed:
    case PSingle:
        planSplit(area);
        break;
    case POptions:
    case PSingleOptions:
        planOptions(area);
        break;
    case PReview:
    case PSingleReview:
        planSummary(area);
        break;
    case PGates: {
        using namespace grafit::disk;
        auto mode = plan.mode();
        auto &review = plan.review;
        if (plan.confirming && review.step == Step::Ready) {
            label(row(0, 7),
                  L("Veriler silinebilir. Onay için aynen yazın.",
                    "Data may be lost. Type exactly to confirm."),
                  18, red, 1);
            label(row(1, 7), phrase(mode), 25, fg, 1);
            label(row(2, 7), plan.consent + "_", 23, blue, 1);
            for (int i = 0; i < int(consentKeys.size()); ++i)
                chip(area.cell(i % 4, 3 + i / 4, 4, 7, gap), PLetter + i,
                     consentKeys[i] == ' ' ? L("Boşluk", "Space") : string(1, consentKeys[i]));
            chip(area.cell(3, 5, 4, 7, gap), PUndo, L("Sil", "Erase"));
            chip(area.cell(0, 6, 2, 7, gap), Back, L("Vazgeç", "Cancel"));
            chip(area.cell(1, 6, 2, 7, gap), plan.consent == phrase(mode) ? PCommit : 0,
                 L("GPT'yi değiştir", "Change GPT"), plan.consent == phrase(mode));
            break;
        }
        bool local = plan.local;
        if (local && mode != Mode::Invalid && !plan.checked) {
            card(row(0, 5), 0, L("Fiziksel bölümleme", "Partition disk"),
                 L("USB'ye GPT yedeği alınır.", "Saves a GPT backup on USB."),
                 artwork::partitionMap);
            paragraphs(
                {area.x, area.y + area.h / 5, area.w, area.h * 2 / 5},
                L("Tek bir ext4 USB disk bağlayın. Bu işlem yalnızca bölüm tablosunu değiştirir. "
                  "Dosyalar taşınmaz ve işletim sistemi kurulmaz. Veri alanı silinebilir.",
                  "Connect one ext4 USB drive with free space. This changes the partition table "
                  "only. Files are not moved and no OS is installed. Data can be lost."),
                18, fg);
            chip(row(3, 5), PAttest,
                 (plan.backup ? "[x]  " : "[ ]  ") + L("Yedeğimi ve geri dönüş yolunu doğruladım",
                                                       "I verified my backup and recovery path"),
                 plan.backup);
            chip(row(4, 5), plan.backup ? PInspect : 0,
                 L("GPT’yi USB’ye yedekle ve denetle", "Save GPT to USB and check"), plan.backup);
            break;
        }
        const string keys[]{L("Bağımsız Recovery", "Standalone Recovery"),
                            L("Pil ve sıcaklık", "Battery and temperature"),
                            L("USB kurtarma diski", "USB recovery media"),
                            local ? L("Yedek beyanı", "Backup acknowledgment")
                                  : L("İmzalı kayıtlar", "Signed receipts"),
                            L("Bölüm boyutları", "Partition sizes"),
                            L("GPT ve geri dönüş", "GPT and rollback"),
                            L("UFS ve kullanım", "UFS and ownership"),
                            L("Android ve OTA", "Android and OTA")};
        const Step stages[]{Step::Profile, Step::Power,  Step::Media, Step::Signature,
                            Step::Layout,  Step::Backup, Step::Busy,  Step::Android};
        for (int i = 0; i < 8; i++) {
            bool failed = review.step == stages[i] || (i == 6 && review.step == Step::Device);
            auto value = local && i == 3 && plan.backup ? L("Onaylandı", "Confirmed")
                         : (plan.checked && failed)     ? L("Engel", "Blocked")
                         : review.step >= Step::Ready   ? L("Geçti", "Passed")
                                                        : L("Bekliyor", "Pending");
            pairRow(i, keys[i], value);
        }
        string note = L("İmzalı kurulum paketi gereklidir.", "Requires signed installation media.");
        if (plan.previous == PSingleReview && !plan.single.extras(true))
            note = L("Ek bölümsüz LinuxOnly stok userdata alanını kullanır.",
                     "LinuxOnly without extras uses stock userdata.");
        else if (mode == Mode::Invalid)
            note = L("Önce yeni düzeni veya stok dönüşünü seçin.",
                     "Select a layout or stock restore first.");
        else if (review.step == Step::Ready)
            note = string(review.resume ? "RESUME · " : "") + "GPT " + review.seal.substr(0, 12) +
                   " · " + to_string(review.begin) + " + " + to_string(review.size) + " B";
        else if (review.step == Step::Done)
            note = L("GPT doğrulandı. Açılıştan önce sistem imajlarını kurun.",
                     "GPT verified. Install system images before boot.");
        else if (review.step == Step::Write)
            note = L("Yazma doğrulanamadı. USB yedeğini koruyun.",
                     "Write unverified. Preserve your USB backup.");
        else if (plan.checked)
            note =
                review.step == Step::Media
                    ? L("Uygun tek USB disk gerekli.", "A single eligible USB drive is required.")
                    : L("Denetim başarısız. GPT değiştirilmedi.", "Check failed. GPT unchanged.");
        label(row(4, 6), note, 17, review.step == Step::Ready ? fg : red, 1);
        chip(area.cell(0, 5, 2, 6, gap), Back, L("Geri dön", "Go back"));
        if (review.step == Step::Ready)
            chip(area.cell(1, 5, 2, 6, gap), PConfirm, L("Veri kaybı onayı", "Data loss consent"),
                 true);
        else if (mode != Mode::Invalid && review.step != Step::Done && review.step != Step::Write)
            chip(area.cell(1, 5, 2, 6, gap), PInspect,
                 local ? L("Yeniden dene", "Retry") : L("Denetle", "Check"), true);
        break;
    }
    case PAB:
        card(row(0), 0, "super · system_a + system_b + linux_swap",
             L("Her sistem kopyası kendi boot yuvasıyla eşleşir.",
               "Each system copy matches its boot slot."),
             artwork::twinLayout);
        card(row(1), 0, "userdata",
             L("Kişisel veriler ve ek uygulamalar ortaktır.",
               "Personal data and extra apps are shared."));
        card(row(2), 0, L("Tasarım aşamasında", "Proposed layout"),
             L("Kurulum yolu doğrulanmadı.", "No verified installation path."));
        checks(3);
        break;
    case PStock:
        card(row(0), 0, L("Ek Linux bölümleri kaldırılır.", "Removes extra Linux partitions."),
             L("Aynı cihaza ait özgün GPT yedeği gerekir.",
               "Requires the original GPT backup from this device."),
             artwork::factoryLayout);
        card(row(1), 0,
             L("Android veri bölümü geri gelir.", "Restores the Android data partition."),
             L("GPT dosyaları kurtarmaz. Kişisel yedek gerekir.",
               "GPT does not restore files. A personal backup is required."));
        card(row(2), 0, L("Stok imajı gerekli", "Stock images required"),
             L("Değişen super için eşleşen stok imaj gerekir.",
               "A modified super requires matching stock images."));
        checks(3);
        break;
    case PAdvanced:
        label(row(0, 5),
              L("Bu roller Android + Fedora'ya eklenemez.",
                "These roles cannot be added to Android + Fedora."),
              18, muted, 1);
        rowInfo(row(1, 5), "linux2", L("En az 40 GiB", "At least 40 GiB"));
        rowInfo(row(2, 5), "windows · NTFS",
                L("En az 50 GiB · Yalnızca alan", "At least 50 GiB · Space only"));
        rowInfo(row(3, 5), "shared", L("Biçim doğrulanmadı", "Format unverified"));
        rowInfo(row(4, 5), L("Özel ad ve sıra", "Custom names and order"),
                L("Gelişmiş profil gerekir", "Advanced profile required"));
        break;
    case PMaint:
        card(row(0), 0, L("Özgün sınırlar", "Original extent"),
             L("Mevcut bölümler ikinci kez ayrılamaz.",
               "Existing partitions cannot be counted twice."),
             artwork::partitionMap);
        card(row(1), 0, L("Küçültme kapalı", "Shrinking disabled"),
             L("Şifreli Android verisi taşınamaz.",
               "Migration of encrypted Android data is unverified."));
        card(row(2), PMap, L("UFS bölümleri", "UFS partitions"),
             L("Güncel boyutları yeniden oku.", "Refresh current sizes."));
        checks(3);
        break;
    }
}
void planTest() {
    planReset();
    auto number = [&](int id, int value) {
        planPress(id);
        for (char c : to_string(value))
            planPress(PDigit + c - '0');
        planPress(PEnter);
        assert(!plan.field);
    };
    planPress(PMixed);
    number(PPool, 463);
    number(PRoot, 128);
    planPress(POptions);
    number(PRescue, 2048);
    planPress(PChangeEsp);
    planPress(PChangeBoot);
    planPress(PChangeSwap);
    planBack();
    assert(plan.dual.android() == 322 * grafit::GiB - 4);
    planPress(PReview);
    assert(planSegments().size() == 7);
    planPress(PGates);
    planBack();
    assert(plan.screen == PReview);
    planBack();
    number(PShare, 50);
    assert(plan.dual.android() == plan.dual.root);
    planBack();
    planPress(PSingle);
    number(PPool, 463);
    planPress(PSingleOptions);
    planPress(PChangeSwap);
    planPress(PSingleReview);
    assert(planSegments().size() == 2 && plan.single.fedora(true) == 455 * grafit::GiB);
    planBack();
    planPress(PPool);
    planPress(PEnter);
    assert(plan.invalid);
    planPress(PCancel);
    assert(plan.single.pool == 463 * grafit::GiB);
    planReset();
}
