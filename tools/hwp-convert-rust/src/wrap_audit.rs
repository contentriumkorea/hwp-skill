//! Compare the line-break modes of each referenced paragraph style.
use crate::paragraph_audit::{attribute, id, records};
use quick_xml::{events::Event, Reader};
use std::collections::HashMap;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Wrap { latin: u8, non_latin: u8 }

fn native_styles(docinfo: &[u8]) -> Result<Vec<Wrap>, String> {
    let mut result=Vec::new();
    for (tag,payload) in records(docinfo)? {
        if tag != 0x19 {continue;}
        let bytes=payload.get(..4).ok_or("Truncated HWP paragraph wrap style")?;
        let bits=u32::from_le_bytes(bytes.try_into().unwrap());
        result.push(Wrap {latin: ((bits>>5)&3) as u8,non_latin: ((bits>>7)&1) as u8});
    }
    Ok(result)
}

fn target_styles(header: &[u8]) -> Result<HashMap<u32, Wrap>, String> {
    let mut reader=Reader::from_reader(header); let mut depth=0usize;
    let mut current:Option<(u32,usize,Option<Wrap>)>=None; let mut result=HashMap::new();
    loop {
        let event=reader.read_event().map_err(|_| "Invalid HWPX paragraph wrap XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty=matches!(event,Event::Empty(_));
                if e.local_name().as_ref()=="paraPr" {
                    if empty || current.is_some(){return Err("Invalid HWPX paragraph style".into());}
                    current=Some((id(e,"id")?,depth,None));
                } else if e.local_name().as_ref()=="breakSetting" {
                    if let Some((_,parent,wrap))=current.as_mut(){if depth==*parent+1 {
                        let latin=match attribute(e,"breakLatinWord")?.as_str(){"KEEP_WORD"=>0,"HYPHENATION"=>1,"BREAK_WORD"=>2,_=>return Err("Unsupported HWPX Latin wrap".into())};
                        // HWPX spells the Korean values opposite to the HWP bit.
                        let non_latin=match attribute(e,"breakNonLatinWord")?.as_str(){"BREAK_WORD"=>0,"KEEP_WORD"=>1,_=>return Err("Unsupported HWPX Korean wrap".into())};
                        if wrap.replace(Wrap{latin,non_latin}).is_some(){return Err("Duplicate HWPX paragraph wrap".into());}
                    }}
                }
                if !empty {depth+=1;}
            }
            Event::End(ref e)=>{depth=depth.checked_sub(1).ok_or("Invalid HWPX header nesting")?;
                if e.local_name().as_ref()=="paraPr" {
                    let (key,parent,wrap)=current.take().ok_or("Missing HWPX paragraph style")?;
                    if parent!=depth || result.insert(key,wrap.ok_or("Missing HWPX paragraph wrap")?).is_some(){return Err("Ambiguous HWPX paragraph wrap".into());}
                }
            }
            Event::DocType(_)=>return Err("HWPX DTD is not allowed".into()),
            Event::Eof=>break,
            _=>{}
        }
    }
    if depth!=0 || current.is_some(){return Err("Incomplete HWPX paragraph wrap XML".into());}
    Ok(result)
}

pub(crate) struct Styles { source:Vec<Wrap>, target:HashMap<u32,Wrap> }
impl Styles {
    pub(crate) fn parse(source:&[u8],target:&[u8])->Result<Self,String>{Ok(Self{source:native_styles(source)?,target:target_styles(target)?})}
    pub(crate) fn compare_section(&self,source:&[u8],target:&[u8])->Result<(),String>{
        let mut native=Vec::new();
        for (tag,payload) in records(source)? {if tag==0x42 {
            let shape=payload.get(8..10).ok_or("Truncated HWP paragraph header")?;
            let value=*self.source.get(u16::from_le_bytes(shape.try_into().unwrap()) as usize).ok_or("Missing HWP paragraph wrap style")?;
            if value.latin>2{return Err("Unsupported HWP Latin wrap".into());}
            native.push(value);
        }}
        let mut reader=Reader::from_reader(target);let mut output=Vec::new();
        loop {match reader.read_event().map_err(|_| "Invalid HWPX section XML")? {
            Event::Start(ref e)|Event::Empty(ref e) if e.local_name().as_ref()=="p"=>{
                if output.len()>=1_000_000{return Err("Too many HWPX paragraphs".into());}
                output.push(*self.target.get(&id(e,"paraPrIDRef")?).ok_or("Missing HWPX paragraph wrap style")?);
            }
            Event::DocType(_)=>return Err("HWPX DTD is not allowed".into()),Event::Eof=>break,_=>{}
        }}
        if native!=output{return Err("HWP and HWPX paragraph wrap differs".into());} Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn pair(latin:u32,korean:u32,target_latin:&str,target_korean:&str)->Result<(),String>{
        let mut info=((42u32<<20)|0x19).to_le_bytes().to_vec();let mut payload=[0u8;42];
        payload[..4].copy_from_slice(&((latin<<5)|(korean<<7)).to_le_bytes());info.extend_from_slice(&payload);
        let header=format!("<h><paraPr id=\"9\"><breakSetting breakLatinWord=\"{target_latin}\" breakNonLatinWord=\"{target_korean}\"/></paraPr></h>");
        let styles=Styles::parse(&info,header.as_bytes())?;let mut body=((22u32<<20)|0x42).to_le_bytes().to_vec();body.extend_from_slice(&[0u8;22]);
        styles.compare_section(&body,br#"<s><p paraPrIDRef="9"/></s>"#)
    }
    #[test]
    fn checks_latin_and_korean_wrap_at_referenced_style() {
        for (i,name) in ["KEEP_WORD","HYPHENATION","BREAK_WORD"].iter().enumerate(){
            for (k,kname) in ["BREAK_WORD","KEEP_WORD"].iter().enumerate(){
                assert!(pair(i as u32,k as u32,name,kname).is_ok());
                assert!(pair(i as u32,k as u32,name,if k==0 {"KEEP_WORD"}else{"BREAK_WORD"}).is_err());
            }
            assert!(pair(i as u32,0,if i==0 {"BREAK_WORD"}else{"KEEP_WORD"},"BREAK_WORD").is_err());
        }
        assert!(pair(3,0,"KEEP_WORD","BREAK_WORD").is_err());
    }
}
