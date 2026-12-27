import {build} from 'esbuild'
import {mkdirSync,writeFileSync} from 'node:fs'
import {execFileSync} from 'node:child_process'
import {createHash} from 'node:crypto'
import {notices} from './licenses.mjs'
const css=execFileSync('node_modules/.bin/tailwindcss',['-i','style.css','--minify'],{encoding:'utf8'})
const bundle=await build({entryPoints:['app.tsx'],bundle:true,write:false,metafile:true,minify:true,
  jsx:'automatic',platform:'browser',target:'safari17',format:'iife',
  define:{'process.env.NODE_ENV':'"production"'}})
const script=bundle.outputFiles[0].text
const hash=createHash('sha256').update(script).digest('base64')
const csp="default-src 'none'; img-src data: blob:; style-src 'unsafe-inline'; script-src 'sha256-"+hash+"'"
mkdirSync('dist',{recursive:true})
writeFileSync('dist/ThirdPartyNotices.txt',await notices(Object.keys(bundle.metafile.inputs)))
writeFileSync('dist/Glass.html','<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="'+csp+'"><meta name="viewport" content="width=device-width,initial-scale=1"><title>轻松解压</title><style>'+css+'</style></head><body><div id="root"></div><script>'+script+'</script></body></html>')
