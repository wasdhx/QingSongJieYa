import {createRoot} from 'react-dom/client'
import {useLayoutEffect, useState, memo} from 'react'
import {GlassButton, GlassButtonGroup, GlassButtonGroupItem, GlassTabs} from '@/components/liquid-glass'
import {Switch} from '@/components/liquid-glass/controls/Switch'
import {ArrowDownToLine, ArrowUpFromLine, FilePlus2, FolderPlus, Folder, SlidersHorizontal,
  KeyRound, Image as PhotoIcon, ListFilter, ChevronDown, ChevronLeft, LoaderCircle, ShieldCheck, X} from 'lucide-react'

const modes=[{value:'extract',label:'解压',icon:<ArrowDownToLine/>},{value:'pack',label:'压缩',icon:<ArrowUpFromLine/>}]
type ShellState = {
  page:string, title:string, pack:boolean, dark:boolean, photo:boolean, recursive:boolean,
  destination:string, filter:string, notice:string, imageID:string,
  custom:boolean, blur:number, dim:number, loading:boolean
}
declare global {
  interface Window {
    updateShell:(state:ShellState,image:string|null)=>void
    webkit:{messageHandlers:{workspace:{postMessage:(action:string | {background:number})=>void}}}
  }
}
const send=(action:string | {background:number})=>window.webkit.messageHandlers.workspace.postMessage(action)

// Give the WebGL lenses real lines to sample. Snap each intersection to a CSS
// pixel and reuse the drop target edges, including after a window resize.
const Grid=memo(function Grid({home}:{home:boolean}){
  const [[width,height],resize]=useState(()=>[innerWidth,innerHeight])
  useLayoutEffect(()=>{
    const measure=()=>resize([innerWidth,innerHeight])
    window.addEventListener('resize',measure)
    return ()=>window.removeEventListener('resize',measure)
  },[])
  const inset=width<=690?12:25
  const top=59,bottom=height-73
  const w=width-2*inset-1,h=bottom-top
  const cols=Math.max(3,2*Math.round((w/40-1)/2)+1)
  const rows=Math.max(2,Math.round(h/40))
  return <div className={'ruling'+(home?'':' quiet')} aria-hidden="true">
    <div className="grid-lines">
      {Array.from({length:cols-1},(_,i)=>
        <i key={'v'+i} className="vertical" style={{left:inset+Math.round(w*(i+1)/cols)}}/>)}
      {Array.from({length:rows+3},(_,i)=>i===1||i===rows+1 ? null :
        <i key={'h'+i} className="horizontal" style={{top:top+Math.round(h*(i-1)/rows)}}/>)}
    </div>
    <div className="guide" style={{left:inset,right:inset}}>
      <i/><i/><i/><i/>
    </div>
  </div>
})

function Shell({page,title,pack,dark,photo,recursive,destination,filter,notice,
                imageID,custom,dim,blur,loading,source}:ShellState & {source:string}) {
  const home=page==='home'
  // The glass engine observes the root style. Its lenses re-sample the
  // backdrop as the user adjusts it, without remounting the controls.
  useLayoutEffect(()=>{
    const style=document.documentElement.style
    style.setProperty('--dim-level',String(dim))
    style.setProperty('--softness',blur+'px')
  },[dim,blur])
  const tint=photo ? .16 : 0
  const options=!pack && (home || page==='queue' || page==='results')
  return <main className={custom?'photo custom':photo?'photo':''} key={imageID || (dark?'night':'day')}>
    {photo?<><img src={source} className="wallpaper" alt="" draggable={false}/><div className={home?'shade':'shade muted'}/></>:
      <Grid home={home}/>}
    <header>
      {page!=='busy' && !home && <div className="back">
        <GlassButton icon={<ChevronLeft/>} tint={tint} iconPosition="start"
          onClick={()=>send('back')} title="返回  ⌘[">返回</GlassButton>
      </div>}
      <div className="modes">
        {home || page==='queue'?
          <GlassTabs aria-label="任务模式" options={modes} value={pack?'pack':'extract'} onValueChange={send}/>:
          <b className="text-sm font-semibold">{title}</b>}
      </div>
      <GlassButtonGroup aria-label="窗口工具" material="clear" tint={photo ? .21 : .09}>
        <GlassButtonGroupItem aria-label="窗口背景" title="窗口背景 · 选择自定义图片" disabled={loading}
          onClick={e=>{
            const rect=e.currentTarget.getBoundingClientRect()
            send({background:rect.left+rect.width/2})
          }}>
          {loading?<LoaderCircle className="animate-spin"/>:<PhotoIcon/>}
        </GlassButtonGroupItem>
        {!pack && page!=='busy' && page!=='archive' &&
          <GlassButtonGroupItem aria-label="密码本" title="密码本" onClick={()=>send('book')}><KeyRound/></GlassButtonGroupItem>}
        {options && <GlassButtonGroupItem aria-label="解压选项" title="解压选项" onClick={()=>send('settings')}><SlidersHorizontal/></GlassButtonGroupItem>}
      </GlassButtonGroup>
    </header>
    {home?<section className="blank">
      <h1>拖入文件或文件夹</h1>
      <p className="hint">{notice || (pack?'统计文件数量和大小，暂不创建压缩包':'支持 ZIP、RAR、7z 和分卷，改过后缀也能识别')}</p>
      <div className="buttons">
        <GlassButton size="xl" tint={tint} icon={<FilePlus2/>} iconPosition="start" onClick={()=>send('file')}>选择文件</GlassButton>
        <GlassButton size="xl" tint={tint} icon={<FolderPlus/>} iconPosition="start" onClick={()=>send('folder')}>选择文件夹</GlassButton>
      </div>
    </section>:<div/>}
    <footer>
      {home && (pack?<p className="mini"><ShieldCheck/>仅统计，不创建压缩包</p>:<>
        <div className="preferences">
          <button className="footer-pick" title="选择解压位置" onClick={()=>send('destination')}>
            <Folder/><span className="max-w-36 truncate">{destination || '原文件所在位置'}</span><ChevronDown/>
          </button>
          {destination && <button className="reset" title="恢复原文件所在位置" aria-label="恢复原文件所在位置" onClick={()=>send('reset')}><X/></button>}
          <span className="rule"/>
          <button className="footer-pick" title="文件筛选" onClick={()=>send('filter')}>
            <ListFilter/><span className="max-w-28 truncate">{filter || '全部文件'}</span><ChevronDown/>
          </button>
        </div>
        <Switch size="sm" label="连续解压" labelSide="left" checked={recursive} onChange={v=>send(v?'recursiveOn':'recursiveOff')}/>
      </>)}
    </footer>
  </main>
}

const root=createRoot(document.getElementById('root')!)
let source=''
window.updateShell=(state,image)=>{
  if(image!==null)source=image
  document.documentElement.classList.toggle('dark',state.dark || state.photo)
  root.render(<Shell {...state} source={source}/>)
}
window.addEventListener('contextmenu',e=>e.preventDefault())
