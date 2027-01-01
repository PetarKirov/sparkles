/**
Core allocation-conscious utilities shared by Sparkles packages.

Importing `sparkles.base` brings in the small-buffer, lifetime, text,
styling, styled-IES, and logging primitives.
*/
module sparkles.base;

public import sparkles.base.lifetime;
public import sparkles.base.memory_source;
public import sparkles.base.logger;
public import sparkles.base.log_sinks;
public import sparkles.base.assert_handler;
public import sparkles.base.meta;
public import sparkles.base.pool;
public import sparkles.base.prettyprint;
public import sparkles.base.buffer;
public import sparkles.base.build_stamp;
public import sparkles.base.custom_float;
public import sparkles.base.geometry;
public import sparkles.base.hash;
public import sparkles.base.source_uri;
public import sparkles.base.static_init;
public import sparkles.base.styled_template;
public import sparkles.base.term_caps;
public import sparkles.base.term_color;
public import sparkles.base.term_style;
public import sparkles.base.text;
public import sparkles.base.unique;
