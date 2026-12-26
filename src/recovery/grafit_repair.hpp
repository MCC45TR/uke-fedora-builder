// SPDX-License-Identifier: MIT
// The panel submits only the same fixed operations as the console.
// Remediation always goes back through the touch-confirmation path.
struct CareItem { const char *tr,*en,*key; };
static constexpr CareItem checklist[]={
    {"RPM veritabanı","RPM database","repair rpmdb --dry-run"},
    {"SELinux etiketleri","SELinux labels","repair selinux --dry-run"},
    {"Dosya sistemleri","File systems","repair fstab --dry-run"},
    {"KDE ve GNOME","KDE and GNOME","repair desktop --dry-run"},
    {"Profil izinleri","Profile permissions","repair permissions --dry-run"},
    {"Hizmetler","Services","repair systemd --dry-run"},
    {"Ağ profilleri","Network profiles","repair network --dry-run"},
    {"Bağımlılıklar","Dependencies","repair packages --dry-run"},
    {"Başlangıç imajı","Initramfs","repair initramfs --dry-run"},
    {"Açılış zinciri","Boot chain","repair bootloader --dry-run"},
    {"Başarısız hizmetler","Failed services","systemctl failed"},
    {"Önceki açılış","Previous boot","journal boot -1"},
    {"Hatalar","Errors","journal errors"},
    {"Paket geçmişi","Package history","dnf history"},
    {"RPM bütünlüğü","RPM integrity","rpm verify"},
    {"Disk kullanımı","Disk usage","disk usage"},
    {"Disk denetimi","Disk check","disk check"},
    {"Temizlik planı","Cleanup plan","disk cleanup --dry-run"}
};
int checkGroup=-1,checkItem=-1,checkOffset=0,checkOp=0;
bool checkReady=false,checkReview=false;
vector<string> checkLines;
void clearCheck(){
    checkLines.clear();checkReady=checkReview=false;
    checkItem=-1;checkOffset=checkOp=0;
}
void checkReply(bool failed,const string &data){
    checkReady=!failed && checkOp>=88&&checkOp<=91;
    if(!failed && checkOp==104)checkReady=true;
    checkOp=0;checkOffset=0;
    checkLines.clear();
    if(failed)checkLines.push_back(L("İşlem tamamlanamadı","Operation failed"));
    istringstream rows(data.substr(0,16000));string s;
    while(getline(rows,s)&&checkLines.size()<640){
        string_view text(s);
        while(!text.empty()){
            auto left=text;
            for(int n=0;n<46&&!text.empty();++n)Panel::next(text);
            checkLines.emplace_back(left.substr(0,left.size()-text.size()));
        }
    }
    if(checkLines.empty())checkLines.push_back(L("Kayıt yok","No records"));
    dirty=true;
}
void startCheck(bool apply){
    string cmd=checklist[checkItem].key;
    if(apply){
        if(!checkReady||checkItem>4)return;
        cmd.replace(cmd.find("--dry-run"),9,"CONFIRM");
        checkReady=false;
    }
    replace(cmd.begin(),cmd.end(),' ','\t');
    auto result=toolReply(cmd);
    if(apply&&page==Confirm&&reviewCommand==cmd){checkReview=true;return;}
    if(result.starts_with("queued")&&shellOperation)checkOp=shellOperation;
    else checkReply(true,result);
}
bool checkPress(int id){
    if(page!=Network||netTab!=5||netBusy||!touchPress||id<3150||id>3164)return false;
    if(id==3150){clearCheck();checkGroup=0;}
    else if(id==3151){if(checkItem<0)checkGroup=-1;clearCheck();}
    else if(id==3152&&checkItem<0)checkGroup=(checkGroup+1)%3;
    else if(id>=3153&&id<=3158&&checkItem<0&&checkGroup>=0){
        checkItem=6*checkGroup+id-3153;startCheck(false);
    }
    else if(id==3159)checkOffset=max(0,checkOffset-5);
    else if(id==3160&&checkOffset+5<int(checkLines.size()))checkOffset+=5;
    else if(id==3161&&checkItem>=0)startCheck(true);
    return true;
}
void checkDraw(){
    if(checkItem<0){
        for(int i=0;i<6;++i){
            auto &item=checklist[checkGroup*6+i];
            card(band(15,61).cell(i%2,i/2,2,3,u(8)),3153+i,L(item.tr,item.en),item.key);
        }
        chip(band(80,16).cell(0,0,2,1,u(9)),3151,L("Geri","Back"));
        chip(band(80,16).cell(1,0,2,1,u(9)),3152,L("Sonraki","Next")+" · "+to_string(checkGroup+1)+"/3",true);return;
    }
    auto &item=checklist[checkItem];
    label(band(15,10),L(item.tr,item.en)+"   ·   "+to_string(1+checkOffset/5)+"/"+to_string(max(1,(int(checkLines.size())+4)/5)),20,blue);
    for(int i=0;i<5&&i+checkOffset<int(checkLines.size());++i)
        label(band(26+i*10,10),checkLines[i+checkOffset],16,fg);
    auto col=[&](int i){return band(80,16).cell(i,0,4,1,u(8));};
    chip(col(0),3151,L("Geri","Back"));
    chip(col(1),checkOffset?3159:0,"‹");
    chip(col(2),checkOffset+5<int(checkLines.size())?3160:0,"›");
    if(checkReady)chip(col(3),3161,L("Onar…","Repair…"),true);
}
