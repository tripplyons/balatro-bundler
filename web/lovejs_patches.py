"""Text patches for love.js's emscripten glue (love.js / love.worker.js).

1. LOVE errors. This love.js build compiles LOVE's C++ try/catch blocks out,
   so a love::Exception (missing file, bad shader, ...) flies straight up the
   JS stack to the nearest invoke_vii, which is Lua's luaD_rawrunprotected
   (the only setjmp user). Stock glue then treats it as a normal return and the
   Lua state carries on with garbage. The patch turns the exception into a
   proper Lua runtime error for that protected call: it sets
   L->errorJmp->status = LUA_ERRRUN and resumes through the call's setjmp,
   exactly as luaD_throw would. Offsets are for this wasm32 Lua 5.1 build:
   lua_State.errorJmp at +112, lua_longjmp.b at +4, lua_longjmp.status at +160.
   The exception text goes to /tmp/love_cxx_error, where compat51.lua's
   pcall/xpcall wrappers pick it up as the error message.
2. Saves: expose FS.syncfs as Module.syncSaves so the page can flush saves.
   When IndexedDB is missing or fails (some in-app viewers, such as Kiwix,
   may not offer it), keep saves in localStorage instead; with no storage at
   all, the game still starts and calls Module.noSaveStorage(). Stock love.js
   stops loading for good when the first save sync fails.
   Also expose Module.heapBytes() (current wasm memory size) for debugging.
3. OpenAL. Emscripten's alSourcePlayv / alSourcePausev / alSourceStopv pass
   the source id to AL.setSourceState, which expects the source object, so
   they throw "Cannot read properties of undefined (reading 'length')". LOVE
   calls alSourceStopv from love.audio.stop(), which the game's error handler
   runs, so any Lua error ended on love.js's fatal "Uncaught TypeError" page
   instead of the game's crash screen. Look the source up first.
"""
import re

CXX_TO_LUA = r'''
function loveCxxToLua(e,L){try{var G=typeof GROWABLE_HEAP_I32==="function",H=G?GROWABLE_HEAP_I32():HEAP32,U=G?GROWABLE_HEAP_U8():HEAPU8;
if(!L||(L&3)||U[L+4]!==8)return false;var ej=H[(L+112)>>2];if(!ej||(ej&3))return false;
var msg="LOVE error";try{var vt=H[e>>2];var p=dynCall_ii(H[(vt+8)>>2],e);if(p)msg=UTF8ToString(p)}catch(x){}
try{err("Error: "+msg)}catch(x){}
if(typeof ENVIRONMENT_IS_PTHREAD==="undefined"||!ENVIRONMENT_IS_PTHREAD){try{FS.writeFile("/tmp/love_cxx_error",msg)}catch(x){}}
H[(ej+160)>>2]=2;_setThrew(ej+4,1);return true}catch(x){return false}}
'''

SAVE_FALLBACK = r'''
(function(){var hasIDB=false;try{hasIDB=!!((typeof indexedDB!=="undefined"&&indexedDB)||(typeof window==="object"&&(window.indexedDB||window.webkitIndexedDB)))}catch(e){}
var idbSync=IDBFS.syncfs,useLS=!hasIDB;
function b64(u8){var s="";for(var i=0;i<u8.length;i+=32768)s+=String.fromCharCode.apply(null,u8.subarray(i,i+32768));return btoa(s)}
function unb64(s){var b=atob(s),u=new Uint8Array(b.length);for(var i=0;i<b.length;i++)u[i]=b.charCodeAt(i);return u}
function lsSync(mount,populate,cb){var key="lovejs-saves:"+mount.mountpoint,ls=null;try{ls=window.localStorage;ls.getItem(key)}catch(e){ls=null}
if(!ls){if(!lsSync.warned){lsSync.warned=1;Module["printErr"]("No IndexedDB or localStorage: saves last only until the page closes");if(Module["noSaveStorage"])Module["noSaveStorage"]()}return cb(null)}
try{if(populate){var data=JSON.parse(ls.getItem(key)||"{}");Object.keys(data).sort().forEach(function(p){var e=data[p],full=PATH.join2(mount.mountpoint,p);
if(e.d){try{FS.mkdir(full)}catch(x){}}else{FS.writeFile(full,unb64(e.c),{canOwn:true})}try{FS.utime(full,e.t,e.t)}catch(x){}})}
else{var out={};(function walk(dir,rel){FS.readdir(dir).forEach(function(n){if(n==="."||n==="..")return;var full=PATH.join2(dir,n),r=rel?rel+"/"+n:n,st=FS.stat(full);
if(FS.isDir(st.mode)){out[r]={d:1,t:st.mtime.getTime()};walk(full,r)}else{out[r]={t:st.mtime.getTime(),c:b64(FS.readFile(full))}}})})(mount.mountpoint,"");ls.setItem(key,JSON.stringify(out))}}catch(e){return cb(e)}cb(null)}
IDBFS.syncfs=function(mount,populate,cb){if(useLS)return lsSync(mount,populate,cb);
idbSync(mount,populate,function(err){if(err&&populate){Module["printErr"]("IndexedDB failed ("+err+"); saving to localStorage instead");useLS=true;return lsSync(mount,populate,cb)}cb(err)})}})();
'''


_AL_MULTI = re.compile(r"AL\.setSourceState\(((?:HEAP32|GROWABLE_HEAP_I32\(\))\[pSourceIds\+i\*4>>2\]),")


def patch(text: str, main: bool) -> str:
    text, n = _AL_MULTI.subn(r"AL.setSourceState(AL.currentCtx.sources[\1],", text)
    if n == 0 and "pSourceIds" in text:
        raise SystemExit("love.js layout changed: alSource*v setSourceState calls not found")
    old = 'function invoke_vii(index,a1,a2){var sp=stackSave();try{dynCall_vii(index,a1,a2)}catch(e){stackRestore(sp);'
    if old not in text:
        raise SystemExit("love.js layout changed: invoke_vii not found")
    text = text.replace(old, CXX_TO_LUA + old + 'if(e===e+0&&loveCxxToLua(e,a1))return;', 1)
    if main:
        anchor = "var FS={root:null"
        if anchor not in text:
            raise SystemExit("love.js layout changed: FS object not found")
        text = text.replace(anchor, SAVE_FALLBACK + anchor, 1)
        old = 'FS.syncfs(true,function(err){if(err){Module["printErr"](err)}else{Module.removeRunDependency("IDBFS_sync")}})'
        if old not in text:
            raise SystemExit("love.js layout changed: startup save sync not found")
        text = text.replace(old, 'FS.syncfs(true,function(err){if(err){Module["printErr"](err)}Module.removeRunDependency("IDBFS_sync")})', 1)
        hook = 'window.addEventListener("beforeunload",'
        if hook not in text:
            raise SystemExit("love.js layout changed: save sync hook not found")
        text = text.replace(
            hook,
            'Module["syncSaves"]=function(cb){FS.syncfs(false,cb||function(e){if(e)Module["printErr"](e)})};'
            'Module["heapBytes"]=function(){return buffer.byteLength};' + hook, 1)
    return text
