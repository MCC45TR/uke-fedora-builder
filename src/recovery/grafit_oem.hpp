// SPDX-License-Identifier: MIT
#pragma once
#include "grafit_fastboot.hpp"
#include <future>
#include <sys/statvfs.h>
#include <linux/fs.h>

// Firmware-only ZIPs are data. Never invoke the archive installer or open
// firmware partitions for writing. The early boot chain precedes Recovery.
namespace grafit::oem {
using namespace uke::provision;
using fastboot::Member;
struct Package {
    const char *release;
    uint64_t bytes;
    const char *digest;
    Member images[22];
};
#include "grafit_oem_data.hpp"
inline const Package *byLength(uint64_t n){
    for(auto &p:packages)if(p.bytes==n)return &p;
    return nullptr;
}
inline const Package &identify(int fd){
    struct stat s{};
    require(!fstat(fd,&s) && S_ISREG(s.st_mode),"Regular archive required");
    auto p=byLength(s.st_size);
    require(p && fastboot::hashFile(fd,p->bytes)==p->digest,"Unsupported or corrupt Uke firmware ZIP");
    return *p;
}
inline std::string catalog(){
    std::string out;
    for(const auto &p:packages)out+=std::string(p.release)+"  "+std::to_string(p.bytes)+" B  "+p.digest+"\n";
    return out;
}
inline void decode(int fd,const Member &image,int output=-1){
    fastboot::Stream s(fd,image);
    Bytes buf(256*1024);
    while(s.decoded<image.stored){
        auto n=std::min<uint64_t>(buf.size(),image.stored-s.decoded);
        s.take(buf.data(),n);
        for(size_t pos=0;output>=0 && pos<n;){
            auto wrote=write(output,buf.data()+pos,n-pos);
            if(wrote<0 && errno==EINTR)continue;
            require(wrote>0,"Firmware write failed");
            pos+=wrote;
        }
    }
    s.finish();
    if(output>=0)require(!fsync(output),"Firmware sync failed");
}
inline void verify(int fd,const Package &p){
    for(const auto &m:p.images)decode(fd,m);
}
inline std::string inspect(const fs::path &path,bool compare){
    File f(path);
    const auto &pkg=identify(f.fd);
    verify(f.fd,pkg);
    auto result=std::string(pkg.release)+" 22/22 verified";
    if(!compare)return result;
    for(auto suffix:{"_a","_b"}){
        unsigned matches=0;
        std::string changed;
        for(auto &m:pkg.images){
            auto node=fastboot::target(std::string(m.name)+suffix);
            File part(fs::path("/dev")/node.filename());
            struct stat st{};uint64_t capacity=0;
            require(!fstat(part.fd,&st)&&S_ISBLK(st.st_mode)&&sysfs_block(st.st_rdev)==node&&
                    !ioctl(part.fd,BLKGETSIZE64,&capacity)&&capacity>=m.stored,"Unexpected OEM partition");
            if(fastboot::hashFile(part.fd,m.stored)==m.hash)++matches;
            else changed+=" "+std::string(m.name);
        }
        result+="\nslot "+std::string(suffix+1)+" "+std::to_string(matches)+"/22 equal prefixes";
        if(matches!=22) result+="; different"+changed;
    }
    return result+"\nRead only. Boot compatibility and rollback are not established.";
}
inline void directory(const fs::path &path){
    struct stat st{};
    require(fs::canonical(path)==path&&!lstat(path.c_str(),&st)&&S_ISDIR(st.st_mode)&&
            !st.st_uid&&!(st.st_mode&0022),"Unsafe firmware directory");
}
inline void verifyTree(const fs::path &path,const Package &p){
    directory(path);
    unsigned n=0;
    for([[maybe_unused]] const auto &e:fs::directory_iterator(path))++n;
    require(n==22,"Unexpected staged file count");
    for(auto &m:p.images){
        File f(path/(std::string(m.name)+".img"));
        struct stat st{};
        require(!fstat(f.fd,&st)&&S_ISREG(st.st_mode)&&st.st_nlink==1&&!st.st_uid&&
                !(st.st_mode&0022)&&st.st_size==off_t(m.stored)&&
                fastboot::hashFile(f.fd,m.stored)==m.hash,"Bad staged image");
    }
}
inline void stage(int fd,const fs::path &store,const Package &p){
    directory(store.parent_path());
    if(mkdir(store.c_str(),0700))require(errno==EEXIST,"Cannot create firmware store");
    directory(store);
    auto dest=store/p.release;
    if(fs::exists(fs::symlink_status(dest))){verifyTree(dest,p);return;}
    struct statvfs v{};
    require(!statvfs(store.c_str(),&v)&&uint64_t(v.f_bavail)*v.f_frsize>=(uint64_t(8)<<30)&&
            (!v.f_files || v.f_favail>65536),"Insufficient firmware reserve");
    auto tmp=(store/".import.XXXXXX").string();
    require(mkdtemp(tmp.data()),"Cannot start firmware import");
    try{
        for(auto &m:p.images){
            auto name=fs::path(tmp)/(std::string(m.name)+".img");
            File out(open(name.c_str(),O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600));
            decode(fd,m,out.fd);
        }
        verifyTree(tmp,p);
        File dir(tmp,O_DIRECTORY),parent(store,O_DIRECTORY);
        require(!fsync(dir.fd)&&!renameat2(AT_FDCWD,tmp.c_str(),AT_FDCWD,dest.c_str(),RENAME_NOREPLACE),
                "Cannot publish staged set");
        require(!fsync(parent.fd),"Cannot sync firmware directory");
    }catch(...){
        std::error_code ec;
        fs::remove_all(tmp,ec);
        throw;
    }
}
} // namespace grafit::oem
