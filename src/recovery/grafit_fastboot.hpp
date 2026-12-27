// SPDX-License-Identifier: MIT
#pragma once
#include "grafit_sizes.hpp"
#include <zlib.h>
#include <sys/sysmacros.h>
#include <functional>

// Exact, unmodified archives. Release digests come from independent
// Uke build receipts. Never accept hashes from the USB
// volume, run ZIP scripts, or derive a target path from an archive member.
namespace grafit::fastboot {
using namespace uke::provision;
using U64=std::uint64_t;
using Progress=std::function<void(unsigned,unsigned)>;
constexpr U64 size=2293004063;
constexpr auto digest="bcf6b73e32db3ec831e4def995f527a871c6861005cb35a96d3b5540a9edecd3";
constexpr auto path="/run/uke-upload/payload.zip";
struct Member {
    const char* name;
    U64 offset,compressed,stored,expanded;
    const char* hash;
};
// Offsets describe raw DEFLATE payloads inside this exact SHA-256 pinned ZIP.
// The legacy release names only one slot.
constexpr Member plan[]={
    {"super",124240032,141219049,297932264,4294967296,
    "4f43521adda73dd0b1f5e029ede1a77bea7dede9449d264767c42e400a39e8a1"},
    {"userdata",265459171,2027527086,4826686724,8589934592,
    "9678689cd013bb288dd382807f516c13e2ce4089b3db6f9cad2d9ad831acba5d"},
    {"dtbo",62078002,93806,591761,591761,
    "74958f51ed384f86e542fefe42c2252c4f309339df5c0850287e983db89fcfda"},
    {"boot",9809,62068127,100663296,100663296,
    "0d09f5a0261fc78016fd8fdee6ec21711f5dbc60d7c5bd8d34efbe52539db1e8"}
};
constexpr Member devPlan[]={
    {"super",125349023,143564316,301213160,4294967296,
    "44b89e320d0071a83ffab0de9f4236440e780ef5d12e77a0094a7607ea2d0831"},
    {"userdata",268913429,2089168064,4905928840,8589934592,
    "6efd797150aaf0c428aa166d0b208af4583c9b3c28661555c66daa3f992077a3"},
    {"dtbo_a",62632560,93806,591761,591761,
    "74958f51ed384f86e542fefe42c2252c4f309339df5c0850287e983db89fcfda"},
    {"dtbo_b",62632560,93806,591761,591761,
    "74958f51ed384f86e542fefe42c2252c4f309339df5c0850287e983db89fcfda"},
    {"boot_a",2358081561,62622568,100663296,100663296,
    "19253dc2350bbca41b37e2c89e5bef72fd77058ae5beee6ca0a3437f2c86a1dd"},
    {"boot_b",2420704197,62622568,100663296,100663296,
    "5e48c2bf8ced5c24b9a8d052e3549679cf46a5c2653da2615146c1cad671eedc"}
};
struct Archive {
    U64 bytes;
    const char *sha;
    const Member *members;
    unsigned count;
    const char *superHash,*rootHash;
};
constexpr Archive stable{size,digest,plan,std::size(plan),
    "e6935c0319532895b4825e71095ff21e6cf8b05326806542ecbd57423f043fcb",
    "6febbd062001a83aa98a73a70fcc3970517f0d4a32c8dddc8a8f29c7bec418f9"};
constexpr Archive plasma{2483344730,"560edafe0b6c8ff6c508726a9e14ae3cfbdb68701022fc1ecd1254072351e295",
    devPlan,std::size(devPlan),"4a3ed6fc7165c7cedf3b8aec08b5b563c88e353a8a55520830df55dec1c57fbb",
    "e9f44a8c7a2e2f281b33207a1272a4b3bdfaf0e0a36d6711d8cd59bd4cbf5db4"};
struct Hash {
    std::unique_ptr<EVP_MD_CTX,decltype(&EVP_MD_CTX_free)> ctx{EVP_MD_CTX_new(),EVP_MD_CTX_free};
    Hash(){require(ctx && EVP_DigestInit_ex(ctx.get(),EVP_sha256(),nullptr)==1,"SHA init");}
    void add(const void* p,size_t n){require(EVP_DigestUpdate(ctx.get(),p,n)==1,"SHA update");}
    std::string finish(){
        unsigned char b[32];unsigned n=0;
        require(EVP_DigestFinal_ex(ctx.get(),b,&n)==1 && n==32,"SHA finish");
        std::string s;
        for(auto x:b){s+="0123456789abcdef"[x>>4];s+="0123456789abcdef"[x&15];}
        return s;
    }
};
inline std::string hashFile(int fd,U64 bytes){
    Hash h;
    for(U64 pos=0;pos<bytes;){
        auto data=read_at(fd,pos,std::min<U64>(bytes-pos,1<<20));
        h.add(data.data(),data.size());
        pos+=data.size();
    }
    return h.finish();
}
inline const Archive &authenticate(int fd){
    struct stat st{};
    require(!fstat(fd,&st)&&S_ISREG(st.st_mode),"E_ZIP_FILE");
    const auto &pkg=st.st_size==off_t(plasma.bytes)?plasma:stable;
    require(st.st_size==off_t(pkg.bytes)&&hashFile(fd,pkg.bytes)==pkg.sha,"E_ZIP_DIGEST");
    return pkg;
}
struct Stream {
    z_stream z{};
    int fd;
    Member image;
    Bytes input;
    U64 consumed=0,decoded=0;
    Hash hash;
    bool ended=false;
    Stream(int source,Member m):fd(source),image(m){
        require(inflateInit2(&z,-MAX_WBITS)==Z_OK,"DEFLATE init");
    }
    ~Stream(){inflateEnd(&z);}
    void take(unsigned char* dst,unsigned n){
        require(n<=image.stored-decoded,"Image overflow");
        z.next_out=dst;z.avail_out=n;
        while(z.avail_out){
            require(!ended,"Truncated ZIP member");
            if(!z.avail_in && consumed<image.compressed){
                input=read_at(fd,image.offset+consumed,std::min<U64>(image.compressed-consumed,1<<18));
                z.next_in=input.data();z.avail_in=input.size();consumed+=input.size();
            }
            int rc=inflate(&z,Z_NO_FLUSH);
            require(rc==Z_OK || rc==Z_STREAM_END,"Invalid compressed data");
            ended=rc==Z_STREAM_END;
        }
        hash.add(dst,n);decoded+=n;
    }
    Bytes header(unsigned n){Bytes b(n);take(b.data(),n);return b;}
    void finish(){
        if(!ended){
            unsigned char extra;
            z.next_out=&extra;z.avail_out=1;
            require(inflate(&z,Z_FINISH)==Z_STREAM_END&&z.avail_out==1,"Trailing image bytes");
        }
        require(decoded==image.stored&&consumed==image.compressed&&!z.avail_in&&hash.finish()==image.hash,"Bad image digest");
    }
};
inline std::string transfer(int source,unsigned index,int dest,const Progress& progress,const Archive &pkg=stable){
    require(index<pkg.count,"Invalid partition");
    auto m=pkg.members[index];
    Stream in(source,m);
    Hash expanded;
    Bytes data(1<<20);
    U64 written=0;
    auto emit=[&](U64 bytes,bool raw,unsigned fill){
        require(bytes && bytes<=m.expanded-written,"Invalid extent");
        if(!raw)for(unsigned n=0;n<data.size();n+=4) memcpy(data.data()+n,&fill,4);
        while(bytes){
            unsigned n=std::min<U64>(bytes,data.size());
            if(raw)in.take(data.data(),n);
            expanded.add(data.data(),n);
            if(dest>=0){
                for(unsigned done=0;done<n;){
                    auto count=pwrite(dest,data.data()+done,n-done,written+done);
                    require(count>0,"Write failed");
                    done+=count;
                }
            }
            written+=n;bytes-=n;
            progress(index,unsigned(100*written/m.expanded));
        }
    };
    if(index<2){
        auto h=in.header(28);
        auto chunks=little(h,20,4);
        require(little(h,0,4)==0xed26ff3a && little(h,4,4)==1 && little(h,8,2)==28 &&
                little(h,10,2)==12 && little(h,12,4)==4096 && little(h,16,4)*4096ULL==m.expanded &&
                chunks>0 && chunks<=65536 && !little(h,24,4),"Bad sparse header");
        for(U64 i=0;i<chunks;i++){
            auto c=in.header(12);
            auto kind=little(c,0,2),total=little(c,8,4);
            U64 bytes=little(c,4,4)*4096ULL;
            if(kind==0xcac1 && total==12+bytes)emit(bytes,true,0);
            else if(kind==0xcac2 && total==16)emit(bytes,false,little(in.header(4),0,4));
            else if(kind==0xcac3 && total==12)emit(bytes,false,0);
            else require(false,"Unsupported sparse chunk");
        }
    }else emit(m.stored,true,0);
    in.finish();
    require(written==m.expanded,"Short image");
    auto sum=expanded.finish();
    if(index==0)require(sum==pkg.superHash,"Super digest mismatch");
    if(index==1)require(sum==pkg.rootHash,"Root digest mismatch");
    if(dest>=0){
        require(fsync(dest)==0,"Sync failed");
        require(hashFile(dest,written)==sum,"Readback mismatch");
    }
    return sum;
}
} // namespace grafit::fastboot

namespace grafit::fastboot {
inline int compatibility(int fd){
#ifndef GRAFIT_UI_TEST
    extern int checkRevision(int) asm("fastboot_compatibility");
    return checkRevision(fd);
#else
    (void)fd;return 2;
#endif
}
inline const Archive &verify(int fd,const Progress &progress){
    const auto &pkg=authenticate(fd);
    for(unsigned i=0;i<pkg.count;++i)transfer(fd,i,-1,progress,pkg);
    return pkg;
}
inline fs::path target(const std::string& label){
    const auto ufs=fs::canonical("/sys/devices/platform/soc/1d84000.ufshc");
    require(fs::canonical(ufs/"driver")=="/sys/bus/platform/drivers/ufshcd-qcom","UFS driver");
    fs::path found;
    for(const auto &entry:fs::directory_iterator("/sys/class/block")){
        auto p=fs::canonical(entry.path());
        if(!fs::exists(p/"partition")||!p.string().starts_with(ufs.string()+"/"))continue;
        auto fields="\n"+uke::offline::read(p/"uevent",2048)+"\n";
        if(fields.find("\nPARTNAME="+label+"\n")==std::string::npos)continue;
        require(found.empty()&&fs::is_empty(p/"holders")&&fs::is_empty(p.parent_path()/"holders"),"Busy or duplicate target");
        found=p;
    }
    require(!found.empty(),"Missing UFS partition");
    return found;
}
inline bool canInstall(const Archive &pkg,int revision,bool reviewed){
    return revision==0 || (revision==1 && &pkg==&plasma && reviewed);
}
inline void install(int source,int active,const Progress& progress,bool reviewed=false){
    using namespace grafit::disk;
    require(power()&&(active==1||active==2),"E_POWER_SLOT");
    struct statfs ram{};
    require(!fstatfs(source,&ram)&&ram.f_type==TMPFS_MAGIC,"RAM copy required");
    const auto &pkg=authenticate(source);
    require(canInstall(pkg,compatibility(source),reviewed),"E_ZIP_VERSION");
    require(localProfile(false,&pkg==&plasma),"E_BOOT_PROFILE");
    const auto parent=userdata_lun();
    File disk(fs::path("/dev")/parent.filename());
    const auto geom=verify_lun(disk.fd,parent);
    const auto live=read_snapshot(disk.fd,geom);
    const auto area=physicalArea(live,geom);
    Packet packet{geom,GptAction::linuxOnly,ufs_unit(parent),live,live,live};
    localIdle(disk.fd,packet);
    const std::string suffix=active==1?"_a":"_b";
    std::array<std::unique_ptr<File>,6> devices;
    std::array<fs::path,6> nodes;
    for(unsigned i=0;i<pkg.count;++i){
        const auto &member=pkg.members[i];
        const auto label=std::string(member.name)+(i<2||&pkg==&plasma?"":suffix);
        const U64 capacity=i==0?11274289152ULL:i==1?area.size:
            label.starts_with("dtbo_")?25165824ULL:100663296ULL;
        const auto node=target(label);
        nodes[i]=node;
        require(i<2?node.parent_path()==parent:node.parent_path()==nodes[2].parent_path()&&node.parent_path()!=parent,"Wrong UFS LUN");
        auto handle=std::make_unique<File>(fs::path("/dev")/node.filename(),O_EXCL|O_RDWR);
        struct stat st{};
        U64 bytes=0;int ro=1;
        require(!fstat(handle->fd,&st)&&S_ISBLK(st.st_mode)&&
            uke::offline::trim(uke::offline::read(node/"dev",64))==std::to_string(major(st.st_rdev))+":"+std::to_string(minor(st.st_rdev))&&
            !ioctl(handle->fd,BLKROGET,&ro)&&!ro&&!ioctl(handle->fd,BLKGETSIZE64,&bytes)&&
            bytes==capacity&&bytes>=member.expanded,"Unverified partition geometry");
        if(i<2){
            auto e=android_extent(packet,label,bytes);
            require(number(uke::offline::trim(uke::offline::read(node/"start",64)))*512ULL==e.offset,"Unexpected UFS extent");
        }
        devices[i]=std::move(handle);
    }
    require(power()&&localProfile(false,&pkg==&plasma)&&matches_snapshot(disk.fd,live),"Preflight changed");
    for(unsigned i=0;i<pkg.count;++i){
        require(power()&&matches_snapshot(disk.fd,live),"Power or layout changed");
        transfer(source,i,devices[i]->fd,progress,pkg);
    }
    sync();
}
}
