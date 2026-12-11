//! Validate and restore narrowly supported HWP header/footer control anchors.
use crate::paragraph_audit::attribute;
use quick_xml::{events::Event, Reader};

#[derive(Debug, Clone, PartialEq, Eq)]
struct Control { paragraph: usize, kind: u8, scope: u8, count:u16, width:u32, height:u32, vertical:u8 }

fn native(bytes: &[u8]) -> Result<Vec<Control>, String> {
    let mut at=0usize; let mut paragraph=None; let mut markers=Vec::<(usize,u8)>::new();
    let mut controls=Vec::new(); let mut nested=false;
    while at<bytes.len() {
        let read=|p:usize| -> Result<u32,String> {Ok(u32::from_le_bytes(bytes.get(p..p+4).ok_or("Truncated HWP record")?.try_into().unwrap()))};
        let word=read(at)?;at+=4;let tag=word&0x3ff;let level=(word>>10)&0x3ff;
        let mut len=(word>>20) as usize;if len==0xfff {len=read(at)? as usize;at+=4;}
        let end=at.checked_add(len).filter(|&n|n<=bytes.len()).ok_or("Invalid HWP record length")?;
        let data=&bytes[at..end];at=end;
        if level<=1 {nested=false;}
        if tag==0x42 && level==0 {paragraph=Some(paragraph.map_or(0,|n:usize|n+1));}
        if tag==0x43 && level==1 {
            let anchor=paragraph.ok_or("HWP text has no root paragraph")?;
            if data.len()%2!=0{return Err("Invalid HWP paragraph text".into());}
            let mut pos=0;let mut visible=false;let mut other_control=false;let mut seen_header_footer=false;
            while pos<data.len() {
                let ch=u16::from_le_bytes([data[pos],data[pos+1]]);
                let extended=matches!(ch,1..=9|11|12|14..=23);
                let size=if extended {16}else{2};
                if pos+size>data.len(){return Err("Truncated HWP paragraph control".into());}
                if ch==16 && (&data[pos+2..pos+6]==b"daeh" || &data[pos+2..pos+6]==b"toof") {
                    if visible || other_control || data[pos+14..pos+16]!=[16,0] {return Err("Unsupported HWP header/footer position".into());}
                    markers.push((anchor,if &data[pos+2..pos+6]==b"daeh" {0}else{1}));
                    seen_header_footer=true;
                } else if extended {
                    let id=&data[pos+2..pos+6];
                    if seen_header_footer && (id==b"dces" || id==b"dloc") {return Err("Unsupported HWP section or column control after header/footer".into());}
                    if anchor!=0 || seen_header_footer || (id!=b"dces" && id!=b"dloc") {other_control=true;}
                } else if ch>=32 || matches!(ch,9|10|24|30|31) {visible=true;}
                pos+=size;
            }
        }
        if tag==0x47 && (data.starts_with(b"daeh") || data.starts_with(b"toof")) {
            if level!=1 || data.len()!=12 {return Err("Unsupported HWP header/footer control".into());}
            let flags=u32::from_le_bytes(data[4..8].try_into().unwrap());
            if flags>2 {return Err("Unsupported HWP header/footer properties".into());}
            controls.push(Control {paragraph:paragraph.ok_or("Missing HWP header/footer anchor")?,kind:if data.starts_with(b"daeh"){0}else{1},scope:flags as u8,count:0,width:0,height:0,vertical:0});
            if controls.len()>1024{return Err("Too many HWP header/footer controls".into());}
            nested=true;
        } else if tag==0x48 && nested && level==2 {
            let c=controls.last_mut().ok_or("Missing HWP header/footer")?;
            if c.count!=0 || data.len()!=34 || data[2..4]!=[0,0] || data[16..].iter().any(|&b|b!=0){return Err("Unsupported HWP header/footer sublist".into());}
            c.count=u16::from_le_bytes(data[..2].try_into().unwrap());let props=u32::from_le_bytes(data[4..8].try_into().unwrap());
            if c.count==0 || c.count>1024 || props&!0x60!=0 || (props>>5)>2 {return Err("Unsupported HWP header/footer sublist properties".into());}
            c.vertical=(props>>5) as u8;c.width=u32::from_le_bytes(data[8..12].try_into().unwrap());c.height=u32::from_le_bytes(data[12..16].try_into().unwrap());
        } else if tag==0x47 && nested && level>1 {return Err("Nested HWP header/footer objects are not verified".into());}
    }
    if markers.len()!=controls.len() || markers.iter().zip(&controls).any(|(&(p,k),c)|p!=c.paragraph || k!=c.kind || c.count==0) {return Err("HWP header/footer markers or sublists differ from controls".into());}
    Ok(controls)
}

#[derive(Debug)]
struct Located {control:Control,start:usize,end:usize}
#[derive(Default)]
struct Wrapper {start:usize, paragraph:usize, direct_children:usize, control:Option<Control>, sublist:bool}

fn target(xml:&[u8])->Result<(Vec<Located>,Vec<Option<usize>>),String>{
    let mut reader=Reader::from_reader(xml);let mut stack=Vec::<String>::new();
    let mut roots=0usize;let mut root=None;let mut insertions=Vec::new();
    let mut wrapper:Option<Wrapper>=None;let mut located=Vec::new();
    loop {
        let before=reader.buffer_position() as usize;
        let event=reader.read_event().map_err(|_|"Invalid HWPX header/footer XML")?;
        match event {
            Event::Start(ref e)|Event::Empty(ref e)=>{
                let empty=matches!(event,Event::Empty(_));let name=e.local_name().as_ref().to_owned();
                if name=="p" && stack.as_slice()==["sec"] {if empty{return Err("Empty HWPX root paragraph".into());}root=Some(roots);roots+=1;insertions.push(None);}
                if name=="run" && stack.as_slice()==["sec","p"] && !empty {let p=root.ok_or("Missing root paragraph")?;if insertions[p].is_none(){insertions[p]=Some(reader.buffer_position() as usize);}}
                if name=="ctrl" && stack.as_slice()==["sec","p","run"] {
                    if empty || wrapper.is_some(){return Err("Invalid HWPX control wrapper".into());}
                    wrapper=Some(Wrapper{start:before,paragraph:root.ok_or("Missing root paragraph")?,..Default::default()});
                } else if stack.as_slice()==["sec","p","run","ctrl"] {
                    if let Some(w)=wrapper.as_mut(){
                        w.direct_children+=1;
                        if name=="header" || name=="footer" {
                            if empty || w.control.is_some(){return Err("Invalid HWPX header/footer".into());}
                            let scope=match attribute(e,"applyPageType")?.as_str(){"BOTH"=>0,"EVEN"=>1,"ODD"=>2,_=>return Err("Unsupported HWPX header/footer scope".into())};
                            w.control=Some(Control{paragraph:w.paragraph,kind:if name=="header"{0}else{1},scope,count:0,width:0,height:0,vertical:0});
                        }
                    }
                } else if name=="header" || name=="footer" {return Err("Nested HWPX header/footer is not supported".into());}
                if name=="subList" && stack.len()==5 && stack[..4]==["sec","p","run","ctrl"] && matches!(stack[4].as_str(),"header"|"footer") {
                    let w=wrapper.as_mut().ok_or("Missing HWPX wrapper")?;let c=w.control.as_mut().ok_or("Missing HWPX header/footer")?;
                    if empty || w.sublist || attribute(e,"textDirection")?!="HORIZONTAL" || attribute(e,"lineWrap")?!="BREAK" || attribute(e,"linkListIDRef")?!="0" || attribute(e,"linkListNextIDRef")?!="0" || attribute(e,"hasTextRef")?!="0" || attribute(e,"hasNumRef")?!="0" {return Err("Unsupported HWPX header/footer sublist".into());}
                    c.vertical=match attribute(e,"vertAlign")?.as_str(){"TOP"=>0,"CENTER"=>1,"BOTTOM"=>2,_=>return Err("Unsupported HWPX vertical alignment".into())};
                    c.width=attribute(e,"textWidth")?.parse().map_err(|_|"Invalid HWPX header/footer width")?;c.height=attribute(e,"textHeight")?.parse().map_err(|_|"Invalid HWPX header/footer height")?;w.sublist=true;
                }
                if name=="p" && stack.len()==6 && stack[..4]==["sec","p","run","ctrl"] && matches!(stack[4].as_str(),"header"|"footer") && stack[5]=="subList" {
                    let w=wrapper.as_mut().ok_or("Missing HWPX wrapper")?;let c=w.control.as_mut().ok_or("Missing HWPX header/footer")?;c.count=c.count.checked_add(1).ok_or("Too many HWPX header/footer paragraphs")?;
                }
                if !empty {stack.push(name);}
            }
            Event::End(ref e)=>{
                let name=e.local_name().as_ref().to_owned();
                if stack.pop().as_deref()!=Some(name.as_str()){return Err("Invalid HWPX nesting".into());}
                if name=="ctrl" && stack.as_slice()==["sec","p","run"] {
                    let w=wrapper.take().ok_or("Missing HWPX control wrapper")?;
                    if let Some(control)=w.control {if w.direct_children!=1 || !w.sublist || control.count==0{return Err("Ambiguous HWPX header/footer wrapper".into());}located.push(Located{control,start:w.start,end:reader.buffer_position() as usize});}
                }
                if name=="p" && stack.as_slice()==["sec"] {root=None;}
            }
            Event::DocType(_)=>return Err("HWPX DTD is not allowed".into()),Event::Eof=>break,_=>{}
        }
    }
    if !stack.is_empty() || root.is_some() || wrapper.is_some(){return Err("Incomplete HWPX section".into());}
    Ok((located,insertions))
}

fn compare_section(source:&[u8],xml:&[u8])->Result<(),String>{
    let expected=native(source)?;let (found,_)=target(xml)?;
    if expected!=found.into_iter().map(|x|x.control).collect::<Vec<_>>(){return Err("HWP and HWPX header/footer position or scope differs".into());}Ok(())
}

fn repair_sublist(fragment:&[u8],c:&Control)->Result<Vec<u8>,String>{
    let mut reader=Reader::from_reader(fragment);let mut range=None;
    loop {let start=reader.buffer_position() as usize;match reader.read_event().map_err(|_|"Invalid HWPX header/footer fragment")? {
        Event::Start(ref e) if e.local_name().as_ref()=="subList"=>{if range.is_some(){return Err("Multiple HWPX sublists".into());}range=Some((start,reader.buffer_position() as usize));},
        Event::DocType(_)=>return Err("HWPX DTD is not allowed".into()),Event::Eof=>break,_=>{}
    }}
    let (start,end)=range.ok_or("Missing HWPX header/footer sublist")?;
    let original=std::str::from_utf8(&fragment[start..end]).map_err(|_|"Invalid HWPX sublist encoding")?;
    let vertical=match c.vertical{0=>"TOP",1=>"CENTER",2=>"BOTTOM",_=>return Err("Invalid HWP vertical alignment".into())};
    let mut tag=original.to_owned();
    for (old,new) in [("vertAlign=\"TOP\"".to_string(),format!("vertAlign=\"{vertical}\"")),("textWidth=\"0\"".to_string(),format!("textWidth=\"{}\"",c.width)),("textHeight=\"0\"".to_string(),format!("textHeight=\"{}\"",c.height))] {
        if tag.matches(&old).count()!=1{return Err("Unexpected HWPX header/footer sublist defaults".into());}
        tag=tag.replacen(&old,&new,1);
    }
    let mut out=Vec::new();out.extend_from_slice(&fragment[..start]);out.extend_from_slice(tag.as_bytes());out.extend_from_slice(&fragment[end..]);Ok(out)
}

fn repair_section(source:&[u8],xml:&[u8])->Result<Vec<u8>,String>{
    let expected=native(source)?;let (found,insertion)=target(xml)?;
    if expected.is_empty(){if !found.is_empty(){return Err("Unexpected HWPX header/footer".into());}return Ok(xml.to_vec());}
    if found.len()!=expected.len() || found.iter().any(|x|x.control.paragraph!=0){return Err("Unsupported HWPX header/footer projection".into());}
    let mut used=vec![false;found.len()];let mut edits=Vec::<(usize,usize,Vec<u8>)>::new();let mut inserts=std::collections::BTreeMap::<usize,Vec<u8>>::new();
    for c in &expected {
        let i=found.iter().enumerate().find(|(i,f)|!used[*i] && f.control.kind==c.kind).map(|(i,_)|i).ok_or("Missing HWPX header/footer kind")?;
        let f=&found[i];if f.control.scope!=c.scope || f.control.count!=c.count{return Err("HWPX header/footer scope or paragraph count differs".into());}used[i]=true;
        let dest=if c.paragraph==0 {found[0].start} else {insertion.get(c.paragraph).copied().flatten().ok_or("Missing HWPX header/footer destination")?};
        let fragment=if f.control.width==c.width && f.control.height==c.height && f.control.vertical==c.vertical {xml[f.start..f.end].to_vec()}
            else if f.control.width==0 && f.control.height==0 && f.control.vertical==0 {repair_sublist(&xml[f.start..f.end],c)?}
            else {return Err("Unexpected HWPX header/footer geometry".into());};
        inserts.entry(dest).or_default().extend_from_slice(&fragment);
    }
    for f in &found {edits.push((f.start,f.end,Vec::new()));}
    for (pos,bytes) in inserts {edits.push((pos,pos,bytes));}
    edits.sort_by_key(|e|(e.0,e.1));let mut out=Vec::new();let mut cursor=0;
    for (start,end,replacement) in edits {if start<cursor || end<start || end>xml.len(){return Err("Overlapping HWPX header/footer edits".into());}out.extend_from_slice(&xml[cursor..start]);out.extend_from_slice(&replacement);cursor=end;}
    out.extend_from_slice(&xml[cursor..]);compare_section(source,&out)?;Ok(out)
}

pub(crate) fn patch_archive(source:&[u8],candidate:&[u8])->Result<Vec<u8>,String>{
    use std::{collections::{BTreeMap,HashSet},io::{Cursor,Read,Write}};
    const LIMIT:u64=128*1024*1024;
    fn bounded(mut input:impl Read)->Result<Vec<u8>,String>{let mut out=Vec::new();input.by_ref().take(LIMIT+1).read_to_end(&mut out).map_err(|_|"Cannot read header/footer data")?;if out.len() as u64>LIMIT{return Err("Header/footer data exceeds limit".into());}Ok(out)}
    let mut c=cfb::CompoundFile::open(Cursor::new(source)).map_err(|_|"Invalid HWP compound file")?;
    let header=bounded(c.open_stream("/FileHeader").map_err(|_|"Missing HWP header")?)?;
    if header.len()<40{return Err("Truncated HWP header".into());}
    let compressed=u32::from_le_bytes(header[36..40].try_into().unwrap())&1!=0;
    let mut paths=BTreeMap::new();
    for e in c.read_storage("/BodyText").map_err(|_|"Missing HWP body")? {
        if !e.is_stream() || paths.len()>=4096{return Err("Invalid HWP body storage".into());}
        let name=e.name();let suffix=name.strip_prefix("Section").ok_or("Invalid HWP section")?;
        let i:usize=suffix.parse().map_err(|_|"Invalid HWP section")?;
        if suffix!=i.to_string() || paths.insert(i,format!("/BodyText/{name}")).is_some(){return Err("Ambiguous HWP section".into());}
    }
    if paths.is_empty() || paths.keys().enumerate().any(|(i,n)|i!=*n){return Err("Ambiguous HWP sections".into());}
    let mut sections=BTreeMap::new();let mut count=0;
    for (i,path) in paths {
        let raw=bounded(c.open_stream(path).map_err(|_|"Missing HWP section")?)?;
        let body=if compressed{bounded(flate2::read::DeflateDecoder::new(raw.as_slice()))?}else{raw};
        count+=native(&body)?.len();sections.insert(format!("Contents/section{i}.xml"),body);
    }
    if count==0{return Err("Missing HWP header/footer controls".into());}
    let mut zip=zip::ZipArchive::new(Cursor::new(candidate)).map_err(|_|"Invalid HWPX archive")?;
    if zip.len()>100_000{return Err("Too many HWPX entries".into());}
    let mut writer=zip::ZipWriter::new(Cursor::new(Vec::new()));let mut names=HashSet::new();
    for i in 0..zip.len(){
        let mut e=zip.by_index(i).map_err(|_|"Invalid HWPX entry")?;let name=e.name().to_owned();
        if !names.insert(name.clone()){return Err("Duplicate HWPX entry".into());}
        if let Some(body)=sections.remove(&name){
            let method=e.compression();let xml=bounded(&mut e)?;let patched=repair_section(&body,&xml)?;
            writer.start_file(name,zip::write::SimpleFileOptions::default().compression_method(method)).map_err(|_|"Cannot write HWPX section")?;
            writer.write_all(&patched).map_err(|_|"Cannot write HWPX section")?;
        }else if name.starts_with("Contents/section") && name.ends_with(".xml"){return Err("Unexpected HWPX section".into());}
        else {writer.raw_copy_file(e).map_err(|_|"Cannot copy HWPX entry")?;}
    }
    if !sections.is_empty(){return Err("Missing HWPX section".into());}
    Ok(writer.finish().map_err(|_|"Cannot finish HWPX archive")?.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn record(tag:u32,level:u32,data:&[u8])->Vec<u8>{let mut out=(tag|(level<<10)|((data.len() as u32)<<20)).to_le_bytes().to_vec();out.extend_from_slice(data);out}
    fn marker(id:&[u8;4])->Vec<u8>{let mut x=vec![0u8;16];x[0]=16;x[2..6].copy_from_slice(id);x[14]=16;x}
    fn source()->Vec<u8>{let mut list=[0u8;34];list[0]=1;list[8..12].copy_from_slice(&42520u32.to_le_bytes());list[12..16].copy_from_slice(&4252u32.to_le_bytes());let mut out=record(0x42,0,&[0;22]);out.extend(record(0x43,1,&marker(b"daeh")));out.extend(record(0x47,1,b"daeh\x02\0\0\0\x03\0\0\0"));out.extend(record(0x48,2,&list));out.extend(record(0x42,0,&[0;22]));out.extend(record(0x43,1,&marker(b"daeh")));out.extend(record(0x47,1,b"daeh\x01\0\0\0\x06\0\0\0"));list[4]=0x40;out.extend(record(0x48,2,&list));out}
    #[test]
    fn restores_original_control_anchors_and_checks_scope(){
        let src=source();let xml=br#"<sec><p><run><secPr/><ctrl><colPr/></ctrl><ctrl><header applyPageType="ODD"><subList textDirection="HORIZONTAL" lineWrap="BREAK" vertAlign="TOP" linkListIDRef="0" linkListNextIDRef="0" textWidth="0" textHeight="0" hasTextRef="0" hasNumRef="0"><p><run><t>one</t></run></p></subList></header></ctrl><ctrl><header applyPageType="EVEN"><subList textDirection="HORIZONTAL" lineWrap="BREAK" vertAlign="TOP" linkListIDRef="0" linkListNextIDRef="0" textWidth="0" textHeight="0" hasTextRef="0" hasNumRef="0"><p><run><t>two</t></run></p></subList></header></ctrl><t>body</t></run></p><p><run><t>next</t></run></p></sec>"#;
        assert!(compare_section(&src,xml).is_err());let output=repair_section(&src,xml).unwrap();assert!(compare_section(&src,&output).is_ok());
        let rendered=String::from_utf8(output).unwrap();
        for (from,to) in [("applyPageType=\"EVEN\"","applyPageType=\"ODD\""),("textWidth=\"42520\"","textWidth=\"0\""),("textHeight=\"4252\"","textHeight=\"0\""),("vertAlign=\"BOTTOM\"","vertAlign=\"TOP\"")] {
            assert!(compare_section(&src,rendered.replacen(from,to,1).as_bytes()).is_err());
        }
        let mut invalid=src.clone();let at=invalid.windows(4).position(|b|b==b"daeh").unwrap();invalid[at-2]=17;assert!(native(&invalid).is_err());
        let mut column=marker(b"dloc");column[0]=2;column[14]=2;
        let mut invalid_order=record(0x42,0,&[0;22]);let mut text=marker(b"daeh");text.extend(column);invalid_order.extend(record(0x43,1,&text));
        assert!(native(&invalid_order).is_err());
    }
    #[test]
    fn restores_available_real_hwp_header_positions(){
        use std::io::{Cursor,Read};
        let root=std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tmp/hwpforge-rust-engine-0.16.11/tests/fixtures/user_samples/pages");
        for file in ["sample-header-footer-odd-even.hwp","sample-header-footer-hide-first.hwp"] {
            let path=root.join(file);if !path.is_file(){continue;}
            let input=std::fs::read(path).unwrap();let mut c=cfb::CompoundFile::open(Cursor::new(&input)).unwrap();
            let mut header=Vec::new();c.open_stream("/FileHeader").unwrap().read_to_end(&mut header).unwrap();
            let mut body=Vec::new();c.open_stream("/BodyText/Section0").unwrap().read_to_end(&mut body).unwrap();
            if u32::from_le_bytes(header[36..40].try_into().unwrap())&1!=0 {let mut decoded=Vec::new();flate2::read::DeflateDecoder::new(body.as_slice()).read_to_end(&mut decoded).unwrap();body=decoded;}
            let original=native(&body).unwrap();assert!(!original.is_empty());
            let converted=hwpforge_convert::ops::convert_hwp5(&input,&Default::default()).unwrap();
            let mut z=zip::ZipArchive::new(Cursor::new(&converted.bytes)).unwrap();let mut section=Vec::new();z.by_name("Contents/section0.xml").unwrap().read_to_end(&mut section).unwrap();
            let repaired=repair_section(&body,&section).unwrap();compare_section(&body,&repaired).unwrap();
            if file.contains("odd-even"){assert_eq!(original.iter().map(|c|c.paragraph).collect::<Vec<_>>(),vec![0,5]);assert!(compare_section(&body,&section).is_err());}
            let reference=root.join(file.replace(".hwp",".hwpx"));
            if reference.is_file(){let bytes=std::fs::read(reference).unwrap();let mut archive=zip::ZipArchive::new(Cursor::new(&bytes)).unwrap();let mut reference_section=Vec::new();archive.by_name("Contents/section0.xml").unwrap().read_to_end(&mut reference_section).unwrap();compare_section(&body,&reference_section).unwrap();}
        }
    }
}
