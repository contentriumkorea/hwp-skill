use hwpforge_smithy_hwp5::census_hwp5;
use std::{env, fs::File, io::Read};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let path = env::args_os().nth(1).ok_or("input path required")?;
    let mut input = Vec::new();
    File::open(path)?
        .take(100 * 1024 * 1024 + 1)
        .read_to_end(&mut input)?;
    if input.len() > 100 * 1024 * 1024 {
        return Err("input too large".into());
    }
    let census = census_hwp5(&input)?;
    println!(
        "{}",
        serde_json::to_string(&serde_json::json!({
            "records": census.doc_info.bin_data_records,
            "streams": census.bin_data_streams,
            "formula_headers": census.sections.iter().map(|s| &s.formula_headers).collect::<Vec<_>>(),
        }))?
    );
    Ok(())
}
