// SPDX-License-Identifier: MIT
// Counter deltas use the monotonic clock. A reset starts a new sample.
using Counters=array<uint64_t,40>;
Counters counters{};
array<int,13> cpuBusy{};
vector<array<int,3>> samples;
Clock::time_point sampleAt{};
int monitorTab=0, samplePeriod=2;
bool pauseMonitor=false;
uint64_t readRate=0,writeRate=0,netRate=0;
static int ratioOf(uint64_t a,uint64_t b){
    return b?int(min(100.,100.*a/b)):0;
}
static string compactBytes(uint64_t n){
    static const char* labels[]={"B","KiB","MiB","GiB","TiB"};
    int i=0;
    double size=n;
    while(size>=1024 && i<4){size/=1024;i++;}
    char text[40];snprintf(text,sizeof(text),"%.1f %s",size,labels[i]);return text;
}
void pushSample(const Counters &s, Clock::time_point at){
    auto delta=[&](int i){return s[i]-min(s[i],counters[i]);};
    auto elapsed=chrono::duration_cast<chrono::milliseconds>(at-sampleAt).count();
    bool first=samples.empty();
    auto perSecond=[&](int i)->uint64_t{return first||elapsed<=0?0:uint64_t(delta(i)*1000.0/elapsed);};
    readRate=perSecond(9);writeRate=perSecond(10);netRate=perSecond(38);
    for(int i=0;i<=12;++i)
        cpuBusy[i]=first?-1:ratioOf(delta(13+i*2),delta(12+i*2));
    counters=s;
    sampleAt=at;
    int ram=ratioOf(s[0]-min(s[1],s[0]),s[0]);
    int swap=ratioOf(s[3]-min(s[4],s[3]),s[3]);
    if(samples.size()>=60)samples.erase(samples.begin());
    samples.push_back({ram,max(0,cpuBusy[0]),swap});
    dirty=true;
}
#include "grafit_memory.hpp"
void monitorTick(){
    if(page!=Monitor||pauseMonitor||statusOpen||backlightOff)return;
    auto now=Clock::now();
    if(!samples.empty()&&now<sampleAt+seconds(samplePeriod))return;
    Counters next{};
    if(b && recovery_metrics)recovery_metrics(next.data());
    else if(!b)next={8388608,5623100,941000,2097152,1835520,4,268435456,70000000,88000000,0,0,8};
    pushSample(next,now);
    if(monitorTab==3)refreshMemory();
}
void monitorDraw(){
    heading(L("Performans","Performance"));
    auto a=content();auto line=[&](int i,int h){return Rect{a.x,a.y+i*a.h/100,a.w,h*a.h/100};};
    auto top=line(0,11);
    const array<string,4> tabs={"RAM","CPU",L("Disk ve ağ","Disk & network"),L("Bellek ayarları","Memory settings")};
    for(int i=0;i<4;i++)chip(top.cell(i,0,4,1,u(7)),i==3?3126:3120+i,tabs[i],monitorTab==i);
    if(monitorTab==3){memoryDraw();return;}
    const auto &s=counters;
    auto cardAt=[&](int i,string key,string value){
        auto r=line(14,19).cell(i,0,3,1,u(9));panel(r,cell);
        label(r.cell(0,0,1,2),key,17,muted,1);label(r.cell(0,1,1,2),value,22,fg,1);
    };
    auto percent=[](int n){return n<0?string("…"):to_string(n)+"%";};
    if(monitorTab==0){
        cardAt(0,L("Kullanılabilir","Available"),compactBytes(s[1]*1024));
        cardAt(1,L("Toplam","Total"),compactBytes(s[0]*1024));
        cardAt(2,L("Önbellek","Cache"),compactBytes(s[2]*1024));
    }else if(monitorTab==1){
        cardAt(0,"CPU",percent(cpuBusy[0]));cardAt(1,L("Süreç","Processes"),to_string(s[39]));cardAt(2,L("Sıcaklık","Temperature"),health.cpu);
    }else{
        cardAt(0,L("Okuma","Read"),compactBytes(readRate)+"/s");
        cardAt(1,L("Yazma","Write"),compactBytes(writeRate)+"/s");
        cardAt(2,L("Ağ · RX + TX","Network · RX + TX"),compactBytes(netRate)+"/s");
    }
    auto history=[&](Rect r,int n,Color color,string name){
        panel(r,cell);
        int l=min(r.w/3,u(170));
        label({r.x+u(7),r.y,l-u(10),r.h},name+"  "+(samples.empty()?string("…"):percent(samples.back()[n])),18,fg);
        int width=r.w-l-u(8),height=r.h*3/4;
        for(int i=0;i<int(samples.size());++i){
            int j=60-int(samples.size())+i,h=max(1,height*samples[i][n]/100);
            p.box(r.x+l+j*width/60,r.y+r.h*7/8-h,max(1,width/60-1),h,color);
        }
    };
    if(monitorTab==1){
        int n=clamp(int(s[11]),1,12);
        for(int i=0;i<n;++i){
            auto r=line(36,46).cell(i%3,i/3,3,(n+2)/3,u(5));
            panel(r,cell);
            p.box(r.x,r.y+r.h-u(4),max(0,r.w*cpuBusy[i+1]/100),u(3),mint);
            label(r,"CPU "+to_string(i)+" · "+percent(cpuBusy[i+1]),17,fg,1);
        }
    }else{
        history(line(36,16),0,mint,"RAM");
        history(line(54,16),monitorTab?1:2,blue,monitorTab?"CPU":"Swap");
        label(line(72,11),monitorTab?L("Disk · UFS + USB   /   Ağ · Yerel döngü hariç","Disk · UFS + USB   /   Network · Excludes loopback"):
            "ZRAM   "+compactBytes(s[6])+" → "+compactBytes(s[7])+"   ·   RAM "+compactBytes(s[8]),17,muted,1);
    }
    chip(line(86,14).cell(0,0,3,1,u(8)),3123,pauseMonitor?L("Sürdür","Resume"):L("Duraklat","Pause"));
    chip(line(86,14).cell(1,0,3,1,u(8)),3124,to_string(samplePeriod)+" s");
    chip(line(86,14).cell(2,0,3,1,u(8)),3125,L("Geçmişi temizle","Clear history"));
}
bool monitorPress(int id){
    if(id==3110 && (page==Home||page==SectionMenu)){
        monitorTab=0;
        samples.clear();pauseMonitor=false;section=3;go(Monitor);monitorTick();return true;
    }
    if(page==Monitor&&memoryPress(id))return true;
    if(page==Monitor&&id>=3120&&id<=3122)memoryPending=0;
    if(page!=Monitor||id<3120||id>3125)return false;
    if(id<=3122)monitorTab=id-3120;
    else if(id==3123){pauseMonitor=!pauseMonitor;if(!pauseMonitor)samples.clear();}
    else if(id==3124)samplePeriod=samplePeriod==1?2:samplePeriod==2?5:1;
    else samples.clear();
    monitorTick();
    return true;
}
