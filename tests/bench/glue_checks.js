// Run by build_transforms_check.py with the patched Emscripten functions.
const assert = require('node:assert/strict')
const calls = []
const GLctx = {
  currentArrayBufferBinding: 1,
  currentElementArrayBufferBinding: 1,
  enableVertexAttribArray() {},
  disableVertexAttribArray() {},
  vertexAttribPointer() {},
  drawArrays() { calls.push('arrays') },
  drawElements() { calls.push('elements') },
}
const GL = {
  currentContext: { clientAttribCount: 0, clientBuffers: [{}, {}] },
  preDrawHandleClientVertexAttribBindings() { calls.push('pre') },
  postDrawHandleClientVertexAttribBindings() { calls.push('post') },
}
function draw(expected) {
  calls.length = 0
  _emscripten_glDrawArrays(4, 0, 3)
  _emscripten_glDrawElements(4, 3, 5123, 0)
  assert.deepEqual(calls, expected)
}
const buffered = ['arrays', 'elements']
const client = ['pre', 'arrays', 'post', 'pre', 'elements', 'post']
_emscripten_glEnableVertexAttribArray(0)
_emscripten_glVertexAttribPointer(0, 2, 5126, false, 0, 0)
draw(buffered)
GLctx.currentArrayBufferBinding = 0
for (const index of [0, 1]) {
  _emscripten_glVertexAttribPointer(index, 2, 5126, false, 0, 0)
  _emscripten_glEnableVertexAttribArray(index)
  _emscripten_glEnableVertexAttribArray(index)
}
draw(client)
_emscripten_glDisableVertexAttribArray(0)
_emscripten_glDisableVertexAttribArray(0)
draw(client)
GLctx.currentArrayBufferBinding = 1
_emscripten_glVertexAttribPointer(1, 2, 5126, false, 0, 0)
draw(buffered)

const Module = {}
const PATH_FS = require('node:path').posix
let finish
const FS = {
  cwd: () => '/home/web_user',
  trackingDelegate: {},
  tracking: {openFlags: {WRITE: 2}},
  syncfs(populate, callback) { finish = callback },
  mkdir() {},
  truncate() {},
};
/* install save hooks */
const file = 'love/profile/settings.jkr'
const events = FS.trackingDelegate
events.onOpenFile(file, 1)
events.onWriteToFile('/tmp/scratch')
assert.equal(Module.savesDirty(), false)
events.onWriteToFile(file)
Module.syncSaves()
events.onDeletePath(file)
finish(null)
assert.equal(Module.savesDirty(), true)
Module.syncSaves(() => {})
finish(Error('storage full'))
assert.equal(Module.savesDirty(), true)
Module.syncSaves()
finish(null)
assert.equal(Module.savesDirty(), false)
events.onMovePath('/tmp/save', file)
assert.equal(Module.savesDirty(), true)
