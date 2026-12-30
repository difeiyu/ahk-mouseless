//! Hint 标签分配（Phase 5，纯编码，不含渲染/输入）。
//!
//! 语义对齐 `modules/Hint.ahk` `AssignTags`：
//! - 标签等长；基数不足时先加长标签长度，而不是在旧 27² 上限静默丢候选。
//! - 按 0 基序号做进制编码，高位在前（对齐 AHK `cs[digit+1] tag` 前缀拼接）。
//!
//! ## 边界（留真机/渲染）
//! - 标签字符集来自配置；本模块默认对齐 AHK `Chars`。标签渲染由覆盖层负责。

// 本模块为 Phase 5 休眠核心，平台/运行时 FFI 接入前不被外部引用；先关闭 dead_code 告警。
#![allow(dead_code)]

/// 默认标签字符集（对齐 AHK `Hint.Chars`）。
pub const DEFAULT_CHARS: &[u8] = b"abcdefghijklmnopqrstuvwxyz;";

/// 按候选数量算所需标签长度（基数 `radix`）；至少 2 位。
pub fn needed_tag_len(count: usize, radix: usize) -> usize {
    if count == 0 {
        return 2;
    }
    let mut tag_len = 2;
    let mut capacity = radix * radix;
    while capacity < count {
        tag_len += 1;
        capacity *= radix;
    }
    tag_len
}

/// 第 `index0`（0 基）个候选的标签；`tag_len` 位、基数 `chars.len()`。
pub fn tag_for(index0: usize, tag_len: usize, chars: &[u8]) -> String {
    let radix = chars.len();
    let mut n = index0;
    let mut digits: Vec<u8> = Vec::with_capacity(tag_len);
    for _ in 0..tag_len {
        let digit = n % radix;
        digits.push(chars[digit]);
        n /= radix;
    }
    digits.reverse(); // 高位在前（AHK 每次把低位字符拼到已串前面）
    String::from_utf8(digits).unwrap_or_default()
}

/// 为一批候选分配等长标签；不改写坐标/句柄。
pub fn assign_tags(candidates: &mut [crate::hint_candidate::Candidate]) {
    let chars = DEFAULT_CHARS;
    let radix = chars.len();
    let tag_len = needed_tag_len(candidates.len(), radix);
    for (i, c) in candidates.iter_mut().enumerate() {
        c.tag = tag_for(i, tag_len, chars);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hint_candidate::Candidate;

    #[test]
    fn tag_len_grows_when_count_exceeds_radix_squared() {
        assert_eq!(needed_tag_len(20, 27), 2);
        assert_eq!(needed_tag_len(27 * 27 + 1, 27), 3);
        assert_eq!(needed_tag_len(0, 27), 2);
    }

    #[test]
    fn tags_are_unique_fixed_length_and_coords_preserved() {
        let mut items: Vec<Candidate> = (1..=20)
            .map(|i| Candidate::rect(i * 10, 5, 20, 16, 0))
            .collect();
        assign_tags(&mut items);

        let len = items[0].tag.len();
        let mut seen = std::collections::HashSet::new();
        for c in &items {
            assert!(!c.tag.is_empty());
            assert_eq!(c.tag.len(), len);
            assert!(seen.insert(c.tag.clone()));
        }
        assert_eq!(seen.len(), 20);
        assert_eq!((items[0].x, items[0].y), (10, 5));
    }

    #[test]
    fn first_tags_match_base_radix_order() {
        assert_eq!(tag_for(0, 2, DEFAULT_CHARS), "aa");
        assert_eq!(tag_for(1, 2, DEFAULT_CHARS), "ab");
        assert_eq!(tag_for(26, 2, DEFAULT_CHARS), "a;");
        assert_eq!(tag_for(27, 2, DEFAULT_CHARS), "ba");
    }
}
