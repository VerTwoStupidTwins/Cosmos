import assert from "node:assert/strict";
import {writeFileSync} from "node:fs";
writeFileSync('credential.json',JSON.stringify({type:"oauth",access:"fake",expires:Date.now()+500000}), {flag:'wx'});
globalThis.fetch = async (url, init) => {
 const payload = JSON.parse(init.body);
 assert.equal(payload.store, false); assert.equal(payload.stream, true);
 assert.equal(payload.model, 'gpt-6.3-astra'); assert.equal(payload.tools, undefined);
 assert.equal(payload.input.length, 1); assert.equal(payload.input[0].content[0].text, 'sample');
 const response = {id:"r1",object:"response",status:"completed",output:[],usage:{input_tokens:10,output_tokens:5,total_tokens:15}};
 const item = {type:"message",role:"assistant",id:"m1",content:[]};
 const events = [
 {type:"response.created",response},
 {type:"response.output_item.added",item,output_index:0},
 {type:"response.content_part.added",part:{type:"output_text",text:""},output_index:0,content_index:0},
 {type:"response.output_text.delta",delta:"reviewed",output_index:0,content_index:0},
 {type:"response.output_item.done",item:{...item,content:[{type:"output_text",text:"reviewed"}]},output_index:0},
 {type:"response.completed",response}];
 return new Response(events.map(e=>"data: "+JSON.stringify(e)+"\n\n").join(""),{headers:{"content-type":"text/event-stream"}});
};
