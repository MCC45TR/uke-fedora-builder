// SPDX-License-Identifier: MIT
struct Extent{
    int id=0;
    uint64_t first=0,last=0,start=0,size=0;
    string name;
    bool editable=false;
    uint64_t limit=0;
    bool canFormat=false;
};
enum { DiskTools=3240,DiskUndo,DiskRemove,DiskRename,DiskFormat,DiskShift,DiskErase,DiskSubmit,
       DiskStart,DiskPrevious,DiskNext,DiskLetter=3252,DiskLast=3290 };
static constexpr string_view partitionKeys="abcdefghijklmnopqrstuvwxyz0123456789-_.";
bool diskTools=false,diskNaming=false,diskUpper=false,diskStart=false;
int diskUndo=0,diskOffset=0;
string diskName;
uint64_t plannedStart=0;
vector<string> drives;
vector<Extent> extents;
string diskMessage,diskPending;
int drive=0,extent=0;
uint64_t sectors=0,sector=0,plannedMiB=0,diskseq=0;
bool removable=false;
Clock::time_point diskAfter{};
void clearDisk(){
    diskPending.clear();diskMessage.clear();drives.clear();extents.clear();removable=false;
    drive=extent=diskUndo=diskOffset=0;
    diskTools=diskNaming=diskStart=false;diskName.clear();
    sectors=sector=diskseq=0;
}
bool askDisk(const string &cmd,string &result,bool apply=false){
    array<char,32768> data{};
    if(!b||!recovery_disk_panel||toolBusy()||!authenticated()||serialLive||netFd>=0){
        result=L("Yerel yönetici oturumu gerekli. Aktarımları kapatın.","Close transfers and use a local administrator session.");return false;
    }
    int rc=recovery_disk_panel(b,cmd.c_str(),apply,data.data(),data.size());
    result=rc<0?L("Disk yanıtı okunamadı","Disk response unavailable"):data.data();
    return rc==0;
}
void diskFormatProgress(){
    array<char,1024> reply{};
    int rc=b&&recovery_disk_panel?recovery_disk_panel(b,"format-status",false,reply.data(),reply.size()):-1;
    string result=rc<0?L("Durum alınamadı","Format status unavailable"):reply.data();
    dirty=true;
    if(!rc&&result.starts_with("busy ")){
        istringstream s(result);
        s>>phase>>doneBytes>>allBytes;
        return;
    }
    go(PartitionMap);
    diskMessage=result;
}
void selectExtent(int idx){
    extent=clamp(idx,0,max(0,int(extents.size())-1));
    diskStart=false;
    if(!extents.empty()){
        plannedMiB=extents[extent].size;
        plannedStart=extents[extent].start;
    }
}
bool parseDrive(const string &reply){
    istringstream stream(reply);
    string line;
    uint64_t bytes=0;
    if(!getline(stream,line))return false;
    istringstream header(line);
    if(!(header>>bytes>>sector>>removable>>diskseq)||!sector||!bytes)return false;
    diskUndo=0;header>>diskUndo;
    sectors=bytes/sector;
    while(getline(stream,line)){
        Extent e;
        istringstream row(line);
        if(!(row>>e.id>>e.first>>e.last>>e.start>>e.size>>e.name))return false;
        if(e.id)row>>e.editable>>e.limit>>e.canFormat;
        if(e.last>=sectors||e.last<e.first||extents.size()>=257)return false;
        extents.push_back(e);
    }
    int selected=0;
    if(diskUndo)for(int i=0;i<int(extents.size());++i)if(extents[i].id==diskUndo)selected=i;
    selectExtent(selected);return !extents.empty();
}
void scanDrives(bool refresh){
    string result;
    sectors=sector=diskseq=0;
    extents.clear();diskPending.clear();diskMessage.clear();removable=false;
    diskNaming=diskTools=false;diskOffset=diskUndo=0;
    if(refresh){
        string previous=drives.empty()?"":drives[drive];
        drives.clear();drive=0;
        if(!askDisk("list",result)){diskMessage=result;return;}
        istringstream list(result);string row;
        while(getline(list,row)){
            auto dev=row.substr(0,row.find(' '));
            if(dev.starts_with("/dev/sd")){
                if(dev==previous)drive=int(drives.size());
                drives.push_back(dev);
            }
        }
    }
    if(drives.empty()){diskMessage=L("Disk bulunamadı","No disks");return;}
    if(!askDisk("view "+drives[drive],result)||!parseDrive(result)){
        diskMessage=result;extents.clear();sectors=0;
    }
}
pair<uint64_t,uint64_t> diskRange(const Extent &e)const{
    if(e.id)return {e.size+1,e.limit};
    if(diskStart)return {e.start,e.start+e.size-1};
    return {1,e.start+e.size-plannedStart};
}
void diskSize(uint64_t value){
    auto &e=extents[extent];
    auto [lo,hi]=diskRange(e);
    if(hi<lo)return;
    if(diskStart){
        plannedStart=clamp(value,lo,hi);
        plannedMiB=min(plannedMiB,e.start+e.size-plannedStart);
    }else plannedMiB=clamp(value,lo,hi);
}
void diskReview(string cmd){
    if(!touchPress||!removable)return;
    diskNaming=diskTools=false;diskOffset=0;
    if(askDisk(cmd,diskMessage)){
        diskPending=cmd;diskAfter=Clock::now()+seconds(2);
    }
}
void diskDraw(){
    heading(L("Bölüm yöneticisi","Partition manager"));
    auto a=content();
    auto band=[&](int y,int h){return Rect{a.x,a.y+a.h*y/100,a.w,a.h*h/100};};
    if(!diskMessage.empty()){
        bool confirm=!diskPending.empty();
        card(band(2,19),0,confirm?L("USB değişikliği · Veri kaybı riski","USB change · Data loss risk"):L("Disk raporu","Disk report"),
             drives.empty()?"":drives[drive],artwork::storage);
        if(confirm){
            paragraphs(band(24,34),diskMessage,17,red);
            paragraphs(band(60,20),diskPending.starts_with("ext4 ")?L("Yalnız boş USB bölümü. Geri alınamaz. Aygıtı çıkarmayın.","Blank USB only. Cannot undo. Do not unplug."):
                L("Yalnız gözden çıkarılabilir USB kullanın. Dosya sistemi değişmez.","Use disposable USB media only. Filesystem unchanged."),17,muted);
        }else{
            istringstream rows(diskMessage);string line;
            for(int i=0;i<diskOffset;++i)getline(rows,line);
            if(diskMessage.find('\n')==string::npos)paragraphs(band(24,54),diskMessage,18,fg);
            else{
                for(int i=0;i<5&&getline(rows,line);++i)label(band(22,47).cell(0,i,1,5),line,16,fg);
                chip(band(70,10).cell(0,0,2,1),diskOffset?DiskPrevious:0,"‹");
                chip(band(70,10).cell(1,0,2,1),getline(rows,line)?DiskNext:0,"›");
            }
        }
        if(!confirm&&extents.empty()&&drives.size()>1){
            chip(band(82,16).cell(0,0,3,1,u(8)),3131,L("Önceki","Previous"));
            chip(band(82,16).cell(1,0,3,1,u(8)),3140,L("Kapat","Close"));
            chip(band(82,16).cell(2,0,3,1,u(8)),3133,L("Sonraki","Next"));
            return;
        }
        chip(band(82,16).cell(0,0,2,1,u(8)),3140,L("Kapat","Close"));
        if(confirm)chip(band(82,16).cell(1,0,2,1,u(8)),3141,L("Dokunarak uygula","Touch to apply"),Clock::now()>=diskAfter);
        else chip(band(82,16).cell(1,0,2,1,u(8)),3132,L("Tara","Scan"));
        return;
    }
    if(diskNaming){
        label(band(1,11),L("GPT adı","GPT name")+"  ·  "+to_string(diskName.size())+"/36",19,muted,1);
        label(band(13,12),diskName+"|",20,fg,1);
        auto pad=band(27,54);
        for(int i=0;i<int(partitionKeys.size());++i){
            char c=partitionKeys[i];
            chip(pad.cell(i%10,i/10,10,4,u(4)),DiskLetter+i,string(1,diskUpper?char(toupper(c)):c));
        }
        chip(pad.cell(9,3,10,4,u(4)),DiskErase,"‹");
        chip(band(83,15).cell(0,0,3,1,u(6)),3140,L("Vazgeç","Cancel"));
        chip(band(83,15).cell(1,0,3,1,u(6)),DiskShift,"Aa",diskUpper);
        chip(band(83,15).cell(2,0,3,1,u(6)),diskName.empty()?0:DiskSubmit,L("İncele…","Review…"));
        return;
    }
    if(diskTools){
        card(band(0,17),0,L("GPT araçları","GPT tools"),drives[drive]+" · "+to_string(sector)+" B/LBA",artwork::storage);
        auto tool=[&](int i,int id,string title){chip(band(20,57).cell(i%2,i/2,2,2,u(8)),id,title);};
        tool(0,3138,L("RAM’e yedekle","Save GPT to RAM"));tool(1,3139,L("Karşılaştır","Compare"));
        tool(2,3142,L("Hizalama","Alignment"));tool(3,3143,L("İç düzen","Internal layout"));
        chip(band(81,17),3140,L("Geri","Back"));return;
    }
    chip(band(0,12).cell(0,0,4,1,u(6)),3131,"‹");
    label(band(0,12),drives.empty()?"—":drives[drive]+(sectors?" · "+compactBytes(sectors*sector)+(removable?" USB":" RO"):""),19,fg,1);
    chip(band(0,12).cell(3,0,4,1,u(6)),3133,"›");
    if(extents.empty()){
        chip(band(67,16),3132,L("Tara","Scan"));
        return;
    }
    auto graph=band(15,13);
    panel(graph,rule);
    for(int i=0;i<int(extents.size());++i){
        auto &e=extents[i];
        int l=int(double(e.first)*graph.w/sectors),r=int(double(e.last+1)*graph.w/sectors);
        if(r<=l)continue;
        p.box(graph.x+l,graph.y+(i==extent?0:u(4)),max(1,r-l-1),max(1,graph.h-(i==extent?0:u(8))),
            i==extent?blue:e.id?mix(cell,accent[i%8],95):rule);
    }
    hit(graph,3144);
    auto &e=extents[extent];
    string key=e.id?"#"+to_string(e.id)+"  "+e.name:L("Boş alan","Unallocated");
    string detail=compactBytes((e.last-e.first+1)*sector)+" · LBA "+to_string(e.first)+"–"+to_string(e.last);
    chip(band(32,17).cell(0,0,6,1),3134,"‹");
    chip(band(32,17).cell(5,0,6,1),3135,"›");
    auto mid=band(31,19).pad(a.w/6+u(6),0);
    label(mid.cell(0,0,1,2),key+"  ·  "+to_string(extent+1)+"/"+to_string(extents.size()),20,fg,1);
    label(mid.cell(0,1,1,2),detail,16,muted,1);
    auto [lo,hi]=diskRange(e);
    if(removable&&hi>=lo&&(!e.id||e.editable)){
        uint64_t value=diskStart?plannedStart:plannedMiB;
        chip(band(53,13).cell(0,0,5,1),value>lo?3136:0,"−");
        chip(band(53,13).cell(4,0,5,1),value<hi?3137:0,"+");
        auto size=band(53,13).pad(a.w/5+u(6),0);
        panel(size,cell);hit(size,3145);
        label(size,(diskStart?L("Başlangıç ","Start "):L("Boyut ","Size "))+to_string(value)+" / "+to_string(hi)+" MiB",18,fg,1);
        p.box(size.x,size.y+size.h-u(4),int(double(size.w)*(value>=lo?value-lo+1:0)/(hi-lo+1)),u(3),mint);
    }else label(band(53,13),removable&&e.editable?L("Bitişik boş alan yok","No adjacent space"):
        L("Salt okunur · GPT","Read only · GPT"),18,muted,1);
    auto keyAt=[&](int i,int id,string title){chip(band(69,14).cell(i,0,3,1,u(7)),id,title);};
    keyAt(0,3132,L("Yenile","Refresh"));keyAt(1,DiskTools,L("GPT araçları","GPT tools"));
    keyAt(2,diskUndo?DiskUndo:0,L("Geri al","Undo")+(diskUndo?" #"+to_string(diskUndo)+"…":""));
    auto bottom=band(85,14);
    if(removable&&e.editable){
        int n=e.canFormat?4:3;
        chip(bottom.cell(0,0,n,1,u(6)),DiskRename,L("Ad ver…","Name…"));
        chip(bottom.cell(1,0,n,1,u(6)),DiskRemove,L("Sil…","Delete…"));
        chip(bottom.cell(2,0,n,1,u(6)),plannedMiB>e.size?3146:0,L("Büyüt…","Grow…"));
        if(e.canFormat)chip(bottom.cell(3,0,n,1,u(6)),DiskFormat,"ext4…");
    }else if(removable&&!e.id&&e.size){
        chip(bottom.cell(0,0,2,1,u(6)),DiskStart,diskStart?L("Boyutu ayarla","Set size"):L("Başlangıcı ayarla","Set start"));
        chip(bottom.cell(1,0,2,1,u(6)),3146,L("Oluştur…","Create…"));
    }else chip(bottom,3143,L("İç düzen","Internal layout"));
}
bool diskPress(int id){
    if(id==3130&&page==SectionMenu){
        if(!toolBusy()&&netFd<0&&!serialLive)begin(FileAuth,PartitionMap);
        else notice(L("Önce bağlantıları kapatın","Close connections first"),Home);
        return true;
    }
    if(page!=PartitionMap)return false;
    if(id==Back&&(!diskMessage.empty()||diskNaming||diskTools))id=3140;
    if((id<3131||id>3146)&&(id<DiskTools||id>DiskLast))return false;
    if(id==3140){
        diskPending.clear();diskMessage.clear();diskOffset=0;diskNaming=diskTools=false;
        if(extents.empty()&&!drives.empty()&&sectors)scanDrives(false);
        return true;
    }
    if(id==DiskPrevious||id==DiskNext){
        if(diskPending.empty())diskOffset=max(0,diskOffset+(id==DiskNext?5:-5));
        return true;
    }
    if(id==3132&&diskPending.empty()){scanDrives(true);return true;}
    if(drives.empty())return true;
    if((id==3131||id==3133)&&diskPending.empty()){
        drive=(drive+int(drives.size())+(id==3133?1:-1))%int(drives.size());scanDrives(false);return true;
    }
    if(id==3141){
        if(diskPending.empty()||!touchPress)return true;
        auto cmd=diskPending;auto now=Clock::now();
        if(now<diskAfter)return true;
        diskPending.clear();
        if(now>diskAfter+seconds(43))diskMessage=L("Süre doldu","Expired");
        else if(askDisk(cmd,diskMessage,true)&&diskMessage=="started"&&cmd.starts_with("ext4 ")){
            operation=41;jobPath=drives[drive]+" #"+to_string(extents[extent].id);
            doneBytes=allBytes=0;cancelling=paused=false;phase.clear();
            go(Transfer);
        }
        extents.clear();return true;
    }
    if(!diskMessage.empty()||extents.empty())return true;
    auto &e=extents[extent];
    string node=drives[drive];
    auto target=node+" "+to_string(e.id);
    if(diskNaming){
        if(id==DiskErase&&!diskName.empty())diskName.pop_back();
        if(id==DiskShift)diskUpper=!diskUpper;
        if(id==DiskSubmit&&!diskName.empty())diskReview("rename "+target+" "+diskName);
        if(id>=DiskLetter&&id<=DiskLast&&diskName.size()<36){
            char c=partitionKeys[id-DiskLetter];
            diskName+=diskUpper?char(toupper(c)):c;
        }
        return true;
    }
    switch(id){
    case DiskTools:diskTools=true;break;
    case DiskUndo:if(diskUndo)diskReview("undo "+node);break;
    case DiskRemove:if(e.editable)diskReview("remove "+target);break;
    case DiskRename:if(e.editable){diskNaming=true;diskUpper=false;diskName.clear();}break;
    case DiskFormat:if(e.canFormat)diskReview("ext4 "+target);break;
    case DiskStart:if(!e.id&&e.size)diskStart=!diskStart;break;
    case 3134:case 3135:selectExtent((extent+int(extents.size())+(id==3135?1:-1))%int(extents.size()));break;
    case 3136:case 3137:{
        auto value=diskStart?plannedStart:plannedMiB;
        if(id==3137||value)diskSize(id==3137?value+1:value-1);
        break;
    }
    case 3138:case 3139:case 3142:
        askDisk(string(id==3138?"backup-gpt ":id==3139?"compare ":"align-check ")+node,diskMessage);break;
    case 3143:if(touchPress){go(Home);press(OpenPlanner);}break;
    case 3144:case 3145:
        for(auto &key:buttons)if(key.id==id&&tapX>=key.x&&key.w>0){
            double f=clamp(double(tapX-key.x)/key.w,0.,1.);
            if(id==3145){
                auto [lo,hi]=diskRange(e);
                if(hi>=lo)diskSize(lo+uint64_t(f*(hi-lo)+.5));
            }
            else for(int i=0;i<int(extents.size());++i)if(extents[i].last>=uint64_t(f*sectors)){selectExtent(i);break;}
        }
        break;
    case 3146:
        if(e.id&&e.editable&&plannedMiB>e.size)diskReview("grow "+target+" "+to_string(plannedMiB));
        else if(!e.id&&plannedMiB)diskReview("create "+node+" "+to_string(plannedStart)+" "+to_string(plannedMiB));
        break;
    }
    return true;
}
