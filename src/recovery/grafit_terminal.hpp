// SPDX-License-Identifier: MIT
// Included in UI. Logical lines reflow on rotation and keyboard changes.
// Only text and SGR colours are rendered. No OSC clipboard or device replies.
static constexpr int TermOlder=1181, TermNewer=1182, TermCopy=1183, TermPaste=1184;
static constexpr Color termDefault=0xe3e7ee;
struct TermRow {
    size_t line, first, end;
};
vector<string> lines{""};
vector<vector<Color>> termInks{1};
vector<TermRow> termRows;
using TermPoint=pair<size_t,size_t>;
TermPoint termStart{}, termEnd{};
bool termSelected=false, termDragging=false;
int termScroll=0, termStep=1, termWidth=1, termHeight=1;
Rect termArea{};
string termClip, termControl;
int termState=0;
Color termInk=termDefault;
void termDeselect() {
    termDragging=termSelected=false;
}
void termClear() {
    termDeselect();
    termScroll=termState=0;
    termInk=termDefault;
    for(auto &s:lines)explicit_bzero(s.data(),s.size());
    explicit_bzero(termClip.data(),termClip.size());
    termClip.clear();
    termControl.clear();
    termRows.clear();
    lines={""};
    termInks.assign(1,{});
}
void termStyle() {
    static constexpr Color palette[]={0x858992,0xf27f7b,0x8edb9f,0xe6c17a,0x83baff,0xd997e8,0x76d2da,0xd1d6dc,
                                      0x9ea8b4,0xff9998,0xa9f4bd,0xffdc95,0xa2ceff,0xe9b0f6,0x94edf0,0xffffff};
    vector<int> values{0};
    for(char c:termControl) {
        if(c==';')values.push_back(0);
        else if('0'<=c&&c<='9')values.back()=min(999,values.back()*10+c-'0');
        else return;
    }
    for(size_t i=0;i<values.size();i++){
        int v=values[i];
        if(v==0||v==39)termInk=termDefault;
        else if(v>=30&&v<=37)termInk=palette[v-30];
        else if(v>=90&&v<=97)termInk=palette[8+v-90];
        else if((v==38||v==48)&&i+1<values.size()){
            int mode=values[++i];
            if(mode==2&&i+3<values.size()){
                auto component=[&](int k){return min(255,values[i+k]);};
                if(v==38)termInk=(component(1)<<16)|(component(2)<<8)|component(3);
                i+=3;
            }else if(mode==5&&i+1<values.size()){
                int n=min(255,values[++i]);
                if(v==48)continue;
                if(n<16)termInk=palette[n];
                else if(n>=232)termInk=(8+(n-232)*10)*0x010101;
                else{
                    auto component=[&](int factor){int k=(n-16)/factor%6;return k?55+40*k:0;};
                    termInk=(component(36)<<16)|(component(6)<<8)|component(1);
                }
            }
        }
    }
}
void output(string_view msg) {
    termRows.clear();
    termDeselect();
    for(unsigned char c:msg) {
        if(termState>=3) {
            termState=(c==7||(termState==4&&c=='\\'))?0:c==27?4:3;
            continue;
        }
        if(c==27){termState=1;termControl.clear();continue;}
        if(termState==1){termState=c=='['?2:c==']'?3:0;continue;}
        if(termState==2){
            if(c>=0x40&&c<=0x7e) {
                termState=0;
                if(c=='m')termStyle();
                if(c=='J'&&termControl=="2")termClear();
                if(c=='K'){
                    explicit_bzero(lines.back().data(),lines.back().size());
                    lines.back().clear();termInks.back().clear();
                }
            } else if(termControl.size()<48)termControl+=char(c);
            else termState=0;
            continue;
        }
        if(c=='\b'){
            auto &s=lines.back();
            if(!s.empty()){
                size_t i=s.size()-1;
                while(i&&(s[i]&0xc0)==0x80)--i;
                s.resize(i);termInks.back().resize(i);
            }
            continue;
        }
        if(c=='\n'||(lines.back().size()>=4096&&(c&0xc0)!=0x80)){
            if(lines.size()>=256){
                lines.erase(lines.begin(),lines.begin()+32);
                termInks.erase(termInks.begin(),termInks.begin()+32);
            }
            lines.emplace_back();
            termInks.emplace_back();
            if(termScroll)++termScroll;
        }
        if(c=='\t'){
            int spaces=4-int(lines.back().size()%4);
            lines.back().append(spaces,' ');termInks.back().insert(termInks.back().end(),spaces,termInk);
        }
        if(c>=32&&c!=127){lines.back()+=char(c);termInks.back().push_back(termInk);}
    }
    dirty=true;
}
TermPoint termPoint(int x,int y) const {
    auto r=termRows[clamp((y-termArea.y)/termStep,0,int(termRows.size())-1)];
    string_view text=string_view(lines[r.line]).substr(r.first,r.end-r.first);
    int col=max(0,(x-termArea.x)/termWidth);
    while(col-->0&&!text.empty())Panel::next(text);
    return {r.line,r.end-text.size()};
}
bool termTouch(int x,int y,bool down) {
    if(page!=Terminal||statusOpen||termRows.empty())return false;
    if(down){
        if(x<termArea.x||x>=termArea.x+termArea.w||y<termArea.y||
           y>=termArea.y+int(termRows.size())*termStep)return false;
        termStart=termEnd=termPoint(x,y);
        termDragging=termSelected=true;
    }else if(termDragging){
        termEnd=termPoint(x,y);
        termDragging=false;
        if(termStart==termEnd){
            termStart.second=0;
            termEnd.second=lines[termStart.first].size();
        }
    }else return false;
    dirty=true;
    return true;
}
void termMotion(int x,int y) {
    if(page==Terminal&&termDragging&&!termRows.empty()&&!statusOpen){
        termEnd=termPoint(x,y);
        dirty=true;
    }
}
bool termAction(int id) {
    if(page!=Terminal||id<TermOlder||id>TermPaste)return false;
    if(id==TermOlder||id==TermNewer){
        termScroll=max(0,termScroll+(id==TermOlder?1:-1)*max(1,termHeight-1));
        termDeselect();
    }else if(id==TermCopy&&termSelected){
        auto [a,b]=minmax(termStart,termEnd);
        explicit_bzero(termClip.data(),termClip.size());
        termClip.clear();
        for(size_t i=a.first;i<=b.first;i++){
            if(i!=a.first)termClip+=' ';
            auto start=i==a.first?a.second:0;
            auto end=i==b.first?b.second:lines[i].size();
            termClip.append(lines[i],start,end-start);
            if(termClip.size()>512){termClip.clear();break;}
        }
        termDeselect();
    }else if(id==TermPaste&&!termClip.empty()&&request==Shell){
        // No newlines or control sequences, no implicit Enter, no root paste.
        termScroll=0;
        type(termClip);
    }
    dirty=true;
    return true;
}
void terminalDraw(Rect a) {
    int h=min(a.h/4,u(44));
    Rect tools{a.x,a.y,a.w,h};
    auto part=[&](int i){return tools.cell(i,0,6,1,u(6));};
    label({a.x,a.y,a.w/3,h},request==Repair?L("root · Yazılabilir","root · Writable"):
          request==Jail?L("Salt okunur","Read only"):"Rust · RAM",17,request==Repair?red:mint);
    chip(part(2),TermOlder,"↑");
    chip(part(3),TermNewer,"↓");
    chip(part(4),termSelected?TermCopy:0,L("Kopyala","Copy"),termSelected);
    chip(part(5),!termClip.empty()&&request==Shell?TermPaste:0,L("Yapıştır","Paste"));
    a.y+=h+u(6);a.h-=h+u(6);
    panel(a,0x101318);
    termArea=a.pad(min(a.w/16,u(12)),min(a.h/10,u(7)));
    termWidth=u(12);
    termStep=max(1,min(u(24),termArea.h/3));
    termHeight=max(1,termArea.h/termStep);
    int cols=max(1,termArea.w/termWidth);
    vector<TermRow> rows;
    for(size_t i=0;i<lines.size();i++){
        string_view text(lines[i]);
        do{
            size_t at=lines[i].size()-text.size();
            for(int j=0;j<cols&&!text.empty();j++)Panel::next(text);
            rows.push_back({i,at,lines[i].size()-text.size()});
        }while(!text.empty());
    }
    termScroll=min(termScroll,max(0,int(rows.size())-termHeight));
    auto end=rows.end()-termScroll;
    termRows.assign(end-min<ptrdiff_t>(end-rows.begin(),termHeight),end);
    auto [lo,hi]=minmax(termStart,termEnd);
    int y=termArea.y;
    for(auto r:termRows){
        int x=termArea.x;
        string_view text=string_view(lines[r.line]).substr(r.first,r.end-r.first);
        while(!text.empty()){
            size_t at=r.end-text.size();
            auto old=text;
            Panel::next(text);
            TermPoint pos{r.line,at};
            bool selected=termSelected&&lo<=pos&&pos<hi;
            if(selected)p.box(x,y,termWidth,termStep,0x335e77);
            auto glyph=old.substr(0,old.size()-text.size());
            if(glyph!=" ")label({x,y,termWidth,termStep},glyph,17,selected?0xffffff:termInks[r.line][at],1);
            x+=termWidth;
        }
        y+=termStep;
    }
}
