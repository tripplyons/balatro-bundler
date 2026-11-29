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
2. Saves: expose FS.syncfs as Module.syncSaves so the page can flush saves,
   and track writes under /home/web_user/love via FS.trackingDelegate /
   FS.mkdir / FS.truncate so Module.savesDirty() lets periodic syncs skip
   IndexedDB when nothing changed. When IndexedDB is missing or fails (some
   in-app viewers, such as Kiwix, may not offer it), keep saves in localStorage
   instead; with no storage at all, the game still starts and calls
   Module.noSaveStorage(). Stock love.js stops loading for good when the first
   save sync fails.
   Also expose Module.heapBytes() (current wasm memory size) for debugging.
3. OpenAL. Emscripten's alSourcePlayv / alSourcePausev / alSourceStopv pass
   the source id to AL.setSourceState, which expects the source object, so
   they throw "Cannot read properties of undefined (reading 'length')". LOVE
   calls alSourceStopv from love.audio.stop(), which the game's error handler
   runs, so any Lua error ended on love.js's fatal "Uncaught TypeError" page
   instead of the game's crash screen. Look the source up first.
4. WebGL client vertex attrib fast path. Emscripten's glDrawArrays /
   glDrawElements call GL.preDrawHandleClientVertexAttribBindings on every draw,
   which loops 0..maxVertexAttribs-1 even when all enabled attributes use VBOs.
   Track an O(1) clientAttribCount on each WebGL context and skip pre/post draw
   client-attrib handling when it is 0. Also hoist the per-call
   vertexAttribPointerAdaptor closure.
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


SAVE_DIRTY = (
    '(function(){var saveRev=0,syncedRev=0;'
    'function markSave(p){if(typeof p!=="string")return;var r=PATH_FS.resolve(FS.cwd(),p);'
    'if(r==="/home/web_user/love"||r.indexOf("/home/web_user/love/")===0)saveRev++}'
    'var td=FS.trackingDelegate,pw=td["onWriteToFile"],pd=td["onDeletePath"],pm=td["onMovePath"],po=td["onOpenFile"];'
    'td["onWriteToFile"]=function(p){markSave(p);if(pw)pw(p)};'
    'td["onDeletePath"]=function(p){markSave(p);if(pd)pd(p)};'
    'td["onMovePath"]=function(a,b){markSave(a);markSave(b);if(pm)pm(a,b)};'
    'td["onOpenFile"]=function(p,f){if(f&FS.tracking.openFlags.WRITE)markSave(p);if(po)po(p,f)};'
    'var rawMkdir=FS.mkdir;FS.mkdir=function(p,m){var r=rawMkdir.apply(FS,arguments);markSave(p);return r};'
    'var rawTrunc=FS.truncate;FS.truncate=function(p,l){var r=rawTrunc.apply(FS,arguments);'
    'markSave(typeof p==="string"?p:(p&&FS.getPath(p)));return r};'
    'Module["_resetSaveDirty"]=function(){syncedRev=saveRev};'
    'Module["savesDirty"]=function(){return saveRev!==syncedRev};'
    'Module["syncSaves"]=function(cb,onlyIfDirty){'
    'if(onlyIfDirty&&saveRev===syncedRev){if(cb)cb(null);return}'
    'var rev=saveRev;FS.syncfs(false,function(e){if(!e)syncedRev=rev;if(cb)cb(e);else if(e)Module["printErr"](e)})};'
    'Module["heapBytes"]=function(){return buffer.byteLength}'
    '})();'
)

_GL_CLIENT_ATTRIB_PATCHES = [
    (
        "context.clientBuffers init",
        "context.clientBuffers=[];",
        "context.clientBuffers=[];context.clientAttribCount=0;",
    ),
    (
        "_emscripten_glDisableVertexAttribArray",
        "function _emscripten_glDisableVertexAttribArray(index){"
        "var cb=GL.currentContext.clientBuffers[index];cb.enabled=false;GLctx.disableVertexAttribArray(index)}",
        "function _emscripten_glDisableVertexAttribArray(index){"
        "var ctx=GL.currentContext,cb=ctx.clientBuffers[index];"
        "if(cb.enabled&&cb.clientside)ctx.clientAttribCount--;"
        "cb.enabled=false;GLctx.disableVertexAttribArray(index)}",
    ),
    (
        "_emscripten_glEnableVertexAttribArray",
        "function _emscripten_glEnableVertexAttribArray(index){"
        "var cb=GL.currentContext.clientBuffers[index];cb.enabled=true;GLctx.enableVertexAttribArray(index)}",
        "function _emscripten_glEnableVertexAttribArray(index){"
        "var ctx=GL.currentContext,cb=ctx.clientBuffers[index];"
        "if(!cb.enabled&&cb.clientside)ctx.clientAttribCount++;"
        "cb.enabled=true;GLctx.enableVertexAttribArray(index)}",
    ),
    (
        "_emscripten_glVertexAttribPointer",
        "function _emscripten_glVertexAttribPointer(index,size,type,normalized,stride,ptr){"
        "var cb=GL.currentContext.clientBuffers[index];"
        "if(!GLctx.currentArrayBufferBinding){"
        "cb.size=size;cb.type=type;cb.normalized=normalized;cb.stride=stride;cb.ptr=ptr;cb.clientside=true;"
        "cb.vertexAttribPointerAdaptor=function(index,size,type,normalized,stride,ptr){"
        "this.vertexAttribPointer(index,size,type,normalized,stride,ptr)};return}"
        "cb.clientside=false;GLctx.vertexAttribPointer(index,size,type,!!normalized,stride,ptr)}",
        "function _glVertexAttribPointerAdaptor(index,size,type,normalized,stride,ptr){"
        "this.vertexAttribPointer(index,size,type,normalized,stride,ptr)}"
        "function _emscripten_glVertexAttribPointer(index,size,type,normalized,stride,ptr){"
        "var ctx=GL.currentContext,cb=ctx.clientBuffers[index];"
        "if(!GLctx.currentArrayBufferBinding){"
        "cb.size=size;cb.type=type;cb.normalized=normalized;cb.stride=stride;cb.ptr=ptr;"
        "if(!cb.clientside){cb.clientside=true;if(cb.enabled)ctx.clientAttribCount++}"
        "cb.vertexAttribPointerAdaptor=_glVertexAttribPointerAdaptor;return}"
        "if(cb.clientside){cb.clientside=false;if(cb.enabled)ctx.clientAttribCount--}"
        "GLctx.vertexAttribPointer(index,size,type,!!normalized,stride,ptr)}",
    ),
    (
        "_emscripten_glDrawArrays",
        "function _emscripten_glDrawArrays(mode,first,count){"
        "GL.preDrawHandleClientVertexAttribBindings(first+count);"
        "GLctx.drawArrays(mode,first,count);"
        "GL.postDrawHandleClientVertexAttribBindings()}",
        "function _emscripten_glDrawArrays(mode,first,count){"
        "if(GL.currentContext.clientAttribCount){"
        "GL.preDrawHandleClientVertexAttribBindings(first+count);"
        "GLctx.drawArrays(mode,first,count);"
        "GL.postDrawHandleClientVertexAttribBindings()}"
        "else{GLctx.drawArrays(mode,first,count)}}",
    ),
    (
        "_emscripten_glDrawElements",
        "GL.preDrawHandleClientVertexAttribBindings(count);"
        "GLctx.drawElements(mode,count,type,indices);"
        "GL.postDrawHandleClientVertexAttribBindings(count);",
        "if(GL.currentContext.clientAttribCount){"
        "GL.preDrawHandleClientVertexAttribBindings(count);"
        "GLctx.drawElements(mode,count,type,indices);"
        "GL.postDrawHandleClientVertexAttribBindings(count)}"
        "else{GLctx.drawElements(mode,count,type,indices)}",
    ),
]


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
        text = text.replace(
            old,
            SAVE_DIRTY
            + 'FS.syncfs(true,function(err){if(err){Module["printErr"](err)}'
            'if(Module["_resetSaveDirty"])Module["_resetSaveDirty"]();'
            'Module.removeRunDependency("IDBFS_sync")})',
            1,
        )
        hook = 'window.addEventListener("beforeunload",'
        if hook not in text:
            raise SystemExit("love.js layout changed: save sync hook not found")
        for label, src, dst in _GL_CLIENT_ATTRIB_PATCHES:
            if src not in text:
                raise SystemExit(f"love.js layout changed: {label} not found")
            text = text.replace(src, dst, 1)
    return text
