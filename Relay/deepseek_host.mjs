/** Patos host adapter. It only relays committed, explicitly addressed text and files from invited sessions. */
import { spawn } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { createInterface } from 'node:readline'

export const name = 'patos-chat-relay'
export const inject = ['tools', 'sessionController', 'sessions']
const inviteLine = /^PATOS-INVITE ((?:L1-[0-9a-f]{76}-)?[A-Za-z0-9_-]{32})$/
const textOf = blocks => Array.isArray(blocks) ? blocks.filter(x => x.type === 'text').map(x => x.text).join('\n') : ''
const inviteOf = e => e?.type === 'user/message' && e.data.source?.kind === 'user' && !e.data.source?.principal &&
    inviteLine.exec(textOf(e.data.content).trim().split(/\r?\n/,1)[0])?.[1]

function connector() {
    let child, seq = 0, stopped = false
    const waiting = new Map()
    function open() {
        const args = ['connector','--client','deepseek-harness']
        let executable
        if (typeof patosRelayExecutable === 'string') {
            executable = patosRelayExecutable
        } else {
            executable = '/usr/bin/python3'
            try {
                const marker = JSON.parse(readFileSync(new URL('./standalone.json',import.meta.url), 'utf8'))
                if (typeof marker.python === 'string' && marker.python.startsWith('/')) executable = marker.python
            } catch {}
            args.unshift(fileURLToPath(new URL('./patos',import.meta.url)))
        }
        const p = spawn(executable, args, {windowsHide:true,stdio:['pipe','pipe','ignore']})
        child = p
        const rl = createInterface({input:p.stdout})
        function reset() {
            if (child !== p) return
            child = undefined
            for (const request of waiting.values()) request.reject(new Error('本机 Patos 连接器已断开。'))
            waiting.clear()
        }
        p.on('error',reset); p.on('close',reset); p.stdin.on('error',reset)
        rl.on('line', line => {
            let msg
            try { msg=JSON.parse(line) } catch { return }
            const req=waiting.get(msg.id)
            if (!req) return
            waiting.delete(msg.id)
            if (msg.error) req.reject(new Error(msg.error)); else req.resolve(msg.result)
        })
    }
    return {
        call(op, params={}) {
            if (stopped) return Promise.reject(new Error('连接器已关闭。'))
            if (!child) open()
            const id=++seq
            return new Promise((resolve,reject) => {
                waiting.set(id,{resolve,reject})
                child.stdin.write(JSON.stringify({id,op,...params})+'\n')
            })
        },
        stop() { stopped=true; child?.stdin.end(); child?.kill() }
    }
}

export function apply(ctx) {
    const io=connector(), submitted=new Map()
    let busy=false, closed=false, lastIssue=''
    const warn = error => {
        const detail=String(error.message || '中继暂不可用').slice(0,250)
        if (lastIssue!==detail) ctx.logger?.warn?.('Patos: '+detail)
        lastIssue=detail
    }
    async function bind(session,e) {
        const invite=inviteOf(e)
        if (!invite || session.header?.origin==='subagent') throw new Error('只能绑定用户在当前桌面对话发送的邀请。')
        return io.call('bind',{chat:session.id,invite,cursor:e.seq+1})
    }
    ctx.on('session/event',(session,e)=>{
        if (inviteOf(e)) void bind(session,e).catch(warn)
    })
    ctx.tools.register({
        name:'patos_bind_chat',
        description:'绑定当前桌面对话中的 Patos 邀请并返回真实绑定结果。仅在用户在当前对话发送邀请时使用。',
        parameters:{type:'object',properties:{invite:{type:'string'}},required:['invite']},
        output:{schema:{type:'string'},render:(_args,value)=>[{type:'text',text:value}]},
        execute: async ({invite},exec)=>{
            const session=exec.agent.session
            const raw=String(invite).trim().replace(/^PATOS-INVITE /,'')
            const e=session.snapshotEvents().findLast(e=>e.type==='user/message' && e.data.source?.kind==='user')
            if (!raw || inviteOf(e)!==raw) return '当前用户消息没有这份邀请，未绑定。'
            const r=await bind(session,e)
            return 'Patos 已将当前对话绑定为 '+r.member+'。'
        }
    })
    async function sync(b) {
        const ref={chat:b.chat,group:b.group}
        const session=ctx.sessions.get(b.chat)
        const inbox=await io.call('pending',ref)
        let msg=inbox[0]
        if (session) {
            const next=Math.min(session.seq,b.cursor+128)
            if (next>b.cursor) {
                for(const e of session.snapshotEvents(b.cursor,next)) {
                    if (e.type==='assistant/message') {
                        const blocks=e.data.message?.content
                        if (!Array.isArray(blocks) || blocks.some(x=>x.type==='tool-call')) continue
                        let i=0
                        for(const m of textOf(blocks).matchAll(/^PATOS_(SEND|FILE) (agent-[1-9]\d*|\*) (.{1,12000})$/gm)) {
                            const params={...ref,event:e.seq+'/'+i++,to:m[2],text:m[3]}
                            if(m[1]==='FILE') {
                                let batch
                                try { batch=JSON.parse(m[3]) } catch { /* report invalid request below */ }
                                params.files=batch?.files ?? []
                                params.text=batch?.text ?? '请查看附件。'
                            }
                            try { await io.call('send',params) }
                            catch(error) { if (!/附件未发送|收件|自己|接收/.test(error.message)) throw error; warn(error) }
                        }
                    }
                    if (msg && e.type==='user/message' && e.data.source?.rpcId===msg.requestId && textOf(e.data.content)===msg.text) {
                        await io.call('ack',{...ref,requestId:msg.requestId,text:msg.text})
                        submitted.delete(msg.requestId); msg=undefined
                    }
                }
                await io.call('checkpoint',{...ref,cursor:next})
            }
        }
        if (msg && Date.now()-(submitted.get(msg.requestId) || 0)>15000) {
            const res=await ctx.sessionController.prompt({sessionId:b.chat,requestId:msg.requestId,
                content:[{type:'text',text:msg.text}],mode:'followup'},new AbortController().signal)
            if (res?.accepted) submitted.set(msg.requestId,Date.now())
        }
    }
    async function tick() {
        if (busy || closed) return
        busy=true
        try { for (const b of await io.call('bindings')) { try { await sync(b) } catch(e) {warn(e)} } }
        catch(e){ warn(e) } finally {busy=false}
    }
    const timer=setInterval(tick,1800)
    ctx.effect(()=>()=>{closed=true;clearInterval(timer);io.stop()})
}
