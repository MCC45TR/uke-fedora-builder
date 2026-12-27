// SPDX-License-Identifier: MIT
array<uint64_t,14> ram{};
int memoryPending=0,memSize=1,memCodec=0;
Clock::time_point memoryAt{};
string memoryStatus;
static string psiValue(uint64_t v){
    if(v>10000)return "—";
    char s[16];snprintf(s,sizeof(s),"%.2f%%",double(v)*0.01);return s;
}
void refreshMemory(){
    if(b&&recovery_ram_info)recovery_ram_info(ram.data());
    else if(!b)ram={21,4,935329792,61263872,0,4158144512,1073741824,2147483648,4294967296,0,60,307200,4096,0};
}
void memoryDraw(){
    auto a=content();auto row=[&](int y,int h){return Rect{a.x,a.y+y*a.h/100,a.w,h*a.h/100};};
    auto tiles=[&](int y,int i,string k,string v){
        auto r=row(y,15).cell(i,0,3,1,u(8));panel(r,cell);
        label(r.cell(0,0,1,2),k,15,muted,1);label(r.cell(0,1,1,2),v,18,fg,1);
    };
    tiles(13,0,L("Bellek baskısı · 10 sn","Memory pressure · 10 s"),psiValue(ram[0]));
    tiles(13,1,L("Tam duraklama","Full stall"),psiValue(ram[1]));
    tiles(13,2,L("Terminal üst sınırı","Terminal limit"),compactBytes(ram[5]));
    if(memoryPending){
        string title=memoryPending==3246?L("ZRAM başlat","Start ZRAM"):memoryPending==3247?
            L("Boş ZRAM’i kapat","Stop empty ZRAM"):L("Takas eğilimi","Swappiness");
        string detail=memoryPending==3246?compactBytes(ram[6+memSize])+" · "+(memCodec?"Zstd":"LZ4"):
            memoryPending==3247?L("Önceki takas ayarı geri yüklenecek.","Restore the original swappiness."):
            to_string(array<int,3>{40,100,150}[memoryPending-3248]);
        panel(row(33,33),cell);
        label(row(35,13),title,23,fg,1);label(row(50,13),detail,20,mint,1);
        label(row(67,12),L("Yalnızca bu açılış için","Until reboot"),17,muted,1);
        chip(row(82,16).cell(0,0,2,1,u(8)),3251,L("İptal","Cancel"));
        chip(row(82,16).cell(1,0,2,1,u(8)),3252,L("Dokunarak uygula","Touch to apply"),true);
        return;
    }
    label(row(29,9),L("Sonraki RAM terminali","Next RAM terminal")+" · "+L("En az 1 GiB sistem payı","1 GiB minimum reserve"),16,muted,1);
    choices(row(39,12),3238,{L("Otomatik","Auto"),"512 MiB","2 GiB"},int(ram[4]));
    if(ram[9]==0){
        choices(row(54,12),3241,{"12.5% · "+compactBytes(ram[6]),"25% · "+compactBytes(ram[7]),"50% · "+compactBytes(ram[8])},memSize);
        auto lower=row(69,14);
        chip(lower.cell(0,0,3,1,u(8)),3244,"LZ4",memCodec==0);
        chip(lower.cell(1,0,3,1,u(8)),3245,"Zstd",memCodec==1);
        chip(lower.cell(2,0,3,1,u(8)),ram[6+memSize]?3246:0,L("ZRAM başlat","Start ZRAM"),true);
    }else if(ram[9]==1){
        choices(row(54,12),3248,{"Swap · 40","Swap · 100","Swap · 150"},ram[10]==40?0:ram[10]==100?1:ram[10]==150?2:-1);
        chip(row(69,14),ram[13]==0?3247:0,ram[13]==0?L("Boş ZRAM’i kapat","Stop empty ZRAM"):
            L("Takas kullanımda · yeniden başlatınca kapanır","Swap in use · clears on reboot"));
    }else{
        label(row(54,14),L("Harici takas veya desteklenmeyen çekirdek","Other swap or unsupported kernel"),17,fg,1);
    }
    string statusLine=L("Anonim","Anonymous")+" "+compactBytes(ram[2])+" · "+L("Geri alınabilir","Reclaimable")+" "+compactBytes(ram[3])+
        " · "+L("Yazma","Writeback")+" "+compactBytes(ram[11]+ram[12]);
    if(!ram[6]&&!ram[9])statusLine=L("ZRAM için en az 1,5 GiB boş bellek gerekir.","ZRAM needs at least 1.5 GiB available.");
    label(row(85,13),memoryStatus.empty()?statusLine:memoryStatus,16,muted,1);
}
bool memoryPress(int id){
    if(id==3126){monitorTab=3;pauseMonitor=false;memoryPending=0;memoryStatus.clear();refreshMemory();dirty=true;return true;}
    if(monitorTab!=3||id<3238||id>3252)return false;
    dirty=true;
    if(id==3251){memoryPending=0;return true;}
    if(!memoryPending&&id>=3241&&id<=3245){
        if(id<3244)memSize=id-3241;else memCodec=id-3244;
        memoryStatus.clear();return true;
    }
    if(!touchPress||!b||!recovery_ram_apply)return true;
    bool limit=id<=3240 && !memoryPending;
    if(!limit && (serialLive||adbLive||ramLive||toolBusy())){memoryStatus=L("Önce aktarımları kapatın.","Close transfers first.");memoryPending=0;return true;}
    if(!(netFd>=0&&status(b,23))&&!authenticated()){memoryPending=0;begin(FileAuth,Monitor);return true;}
    if(memoryPending){
        if(id!=3252)return true;
        if(Clock::now()>memoryAt+seconds(30)){memoryPending=0;return true;}
        id=memoryPending;memoryPending=0;
    }else if(id>=3246&&id<=3250){
        memoryPending=id;memoryAt=Clock::now();return true;
    }else if(id>3240)return true;
    int op=id<=3240?0:id==3246?1:id==3247?2:3;
    unsigned param=op==0?id-3238:op==3?array<int,3>{40,100,150}[id-3248]:memSize;
    int code=recovery_ram_apply(b,op,param,memCodec);
    memoryStatus=code?L("Uygulanamadı. Belleği ve oturumu denetleyin.","Check available memory and session."):
        L("Uygulandı · yeniden başlatana kadar","Applied until reboot");
    refreshMemory();samples.clear();monitorTick();return true;
}
