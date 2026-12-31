//! Live-draft revisions for Stream Typing: the pure half of the app's
//! `StreamTypingSession`.
//!
//! One Backspace removes one extended grapheme cluster, so edits count
//! graphemes. Graphemes compare by canonical equivalence, as Swift's
//! `Character` does: a decomposed "é" is the same letter as a composed one
//! and is not retyped.

use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

/// Press Backspace `delete` times, then type `insert`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Edit {
    pub delete: usize,
    pub insert: String,
}

impl Edit {
    pub fn is_empty(&self) -> bool {
        self.delete == 0 && self.insert.is_empty()
    }
}

/// The smallest edit at the end of `old` that turns it into `new`.
pub fn diff(old: &str, new: &str) -> Edit {
    let same = |a: &str, b: &str| a == b || a.nfd().eq(b.nfd());
    let mut old_rest = old.graphemes(true);
    let mut new_rest = new.graphemes(true);

    loop {
        let before = (old_rest.clone(), new_rest.clone());
        match (old_rest.next(), new_rest.next()) {
            (Some(a), Some(b)) if same(a, b) => {}
            _ => return Edit { delete: before.0.count(), insert: before.1.as_str().to_owned() },
        }
    }
}

/// One live draft. Every edit builds on exactly what was last typed; once
/// someone else touches the text the draft is given up for good.
#[derive(Debug, Default)]
pub struct Draft {
    rendered: String,
    abandoned: bool,
}

impl Draft {
    /// The edit that shows `text`, or `None` once the draft is abandoned.
    /// `owned` says the target still holds exactly what this draft typed.
    pub fn update(&mut self, text: &str, owned: bool) -> Option<Edit> {
        self.abandoned |= !owned;
        if self.abandoned {
            return None;
        }

        let edit = diff(&self.rendered, text);
        if !edit.is_empty() {
            self.rendered = text.to_owned();
        }
        Some(edit)
    }

    /// Escape: take back everything typed, if it is still ours.
    pub fn cancel(mut self, owned: bool) -> Option<Edit> {
        self.update("", owned)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn edit(delete: usize, insert: &str) -> Edit {
        Edit { delete, insert: insert.into() }
    }

    /// What the target field holds after `edit`.
    fn apply(old: &str, edit: &Edit) -> String {
        let kept = old.graphemes(true).count() - edit.delete;
        old.graphemes(true).take(kept).chain([edit.insert.as_str()]).collect()
    }

    #[test]
    fn edits_are_minimal_and_count_graphemes() {
        for (old, new, expected) in [
            ("", "hello", edit(0, "hello")),
            ("hello", "hello world", edit(0, " world")),
            ("hello word", "hello world", edit(1, "ld")),
            ("same", "same", edit(0, "")),
            ("gone", "", edit(4, "")),
            // A family emoji is one Backspace, not seven code points.
            ("hi 👨‍👩‍👧", "hi 👨‍👩‍👦", edit(1, "👨‍👩‍👦")),
            ("👍", "👍🏽", edit(1, "👍🏽")),
            ("🇮🇳", "🇮🇹", edit(1, "🇮🇹")),
            // "e" gains an accent: the letter is replaced, not appended to.
            ("cafe", "cafe\u{301}", edit(1, "e\u{301}")),
            ("नमस", "नमस्ते", edit(1, "स्ते")),
            ("한구", "한국어", edit(1, "국어")),
            ("a\r\nb", "a\r\nc", edit(1, "c")),
        ] {
            assert_eq!(diff(old, new), expected, "{old:?} → {new:?}");
            assert_eq!(apply(old, &expected), new);
        }
    }

    #[test]
    fn canonically_equal_text_is_never_retyped() {
        assert_eq!(diff("caf\u{e9} one", "cafe\u{301} two"), edit(3, "two"));
        assert!(diff("caf\u{e9}", "cafe\u{301}").is_empty());
    }

    #[test]
    fn a_draft_revises_only_what_it_typed() {
        let mut draft = Draft::default();
        assert_eq!(draft.update("I think", true), Some(edit(0, "I think")));
        assert_eq!(draft.update("I think", true), Some(edit(0, "")));
        assert_eq!(draft.update("I thought so", true), Some(edit(3, "ought so")));
        assert_eq!(draft.cancel(true), Some(edit(12, "")));
    }

    #[test]
    fn a_draft_the_user_touched_is_left_alone_for_good() {
        let mut draft = Draft::default();
        draft.update("hello", true);
        assert_eq!(draft.update("hello world", false), None);
        assert_eq!(draft.update("hello world", true), None);
        assert_eq!(draft.cancel(true), None);
    }
}
