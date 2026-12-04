#!/usr/bin/env ruby

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "yaml"
require "json"
require "open3"
require_relative "generate_images"

module TestHelpers
  def run_magick(*args)
    _out, err, st = Open3.capture3(ImageGen.magick, *args)
    raise "magick #{args.inspect} failed: #{err}" unless st.success?
  end

  def make_png(path, geom, transparent: false)
    args = ["-size", geom]
    if transparent
      args += ["xc:none", "-fill", "red", "-draw", "rectangle 10,10 100,100"]
    else
      args += ["gradient:red-blue"]
    end
    args << path
    run_magick(*args)
  end

  def make_jpg(path, geom)
    run_magick("-size", geom, "gradient:green-yellow", path)
  end

  def make_oriented_jpg(path, geom = "200x100", orientation = 6)
    make_jpg(path, geom)
    data = File.binread(path)
    raise "not a JPEG" unless data[0, 2] == "\xFF\xD8".b
    entry = [0x0112, 3, 1, orientation].pack("vvVV")
    tiff = "II".b + [42].pack("v") + [8].pack("V") + [1].pack("v") + entry + [0].pack("V")
    exif = "Exif\x00\x00".b + tiff
    app1 = "\xFF\xE1".b + [exif.bytesize + 2].pack("n") + exif
    File.binwrite(path, data[0, 2].b + app1 + data[2..].b)
  end

  def channels_of(path)
    out, _err, st = Open3.capture3(ImageGen.magick, path, "-format", "%[channels]", "info:")
    raise "identify failed" unless st.success?
    out.strip
  end

  def with_tmp_root
    Dir.mktmpdir("imagegen-test") do |dir|
      FileUtils.mkdir_p(File.join(dir, "_data"))
      FileUtils.mkdir_p(File.join(dir, "img"))
      yield dir
    end
  end

  TEST_ROLES = {
    "gig-flyer" => { "ceiling" => 303.33, "ladder" => [160, 320, 480, 640], "sizes" => "calc(min(100vw, 62.5rem) / 3 - 1.875rem)" },
    "photo" => { "ceiling" => 610, "ladder" => [320, 480, 640, 960, 1280], "sizes" => "(min-width: 64.0625em) calc(62.5rem * 5 / 12 - 1.875rem), calc(100vw - 1.875rem)" },
    "banner" => { "passthrough" => true },
    "background" => { "native_only" => true }
  }.freeze

  def write_registry(root, sources, recipe_version: 1)
    data = { "recipe_version" => recipe_version, "quality" => 82, "roles" => TEST_ROLES, "sources" => sources }
    File.write(File.join(root, "_data", "image_sources.yml"), data.to_yaml)
  end

  def setup_tmp_images(root, sources)
    write_registry(root, sources)
    make_png(File.join(root, "img/portrait.png"), "400x800")
    make_jpg(File.join(root, "img/flyer.jpg"), "900x300")
    make_png(File.join(root, "img/shared.png"), "2000x1000", transparent: true)
    make_png(File.join(root, "img/bg.png"), "64x64", transparent: true)
    make_png(File.join(root, "img/banner.png"), "50x10")
  end

  SOURCES = {
    "/img/portrait.png" => { "roles" => ["photo"] },
    "/img/flyer.jpg" => { "roles" => ["gig-flyer"] },
    "/img/shared.png" => { "roles" => %w[gig-flyer photo] },
    "/img/bg.png" => { "roles" => ["background"] },
    "/img/banner.png" => { "roles" => ["banner"] }
  }.freeze
end

class CandidateWidthsTest < Minitest::Test
  include TestHelpers

  ROLE = { "ceiling" => 303.33, "ladder" => [160, 320, 480, 640] }.freeze

  def test_source_wider_than_ladder_is_capped
    assert_equal [160, 320, 480, 640], ImageGen.candidate_widths(ROLE, 2000)
  end

  def test_terminal_width_between_candidates
    assert_equal [160, 320, 480, 606], ImageGen.candidate_widths(ROLE, 606)
  end

  def test_exact_ladder_width_not_duplicated
    assert_equal [160, 320, 480, 640], ImageGen.candidate_widths(ROLE, 640)
  end

  def test_tiny_source_yields_only_its_own_width
    assert_equal [100], ImageGen.candidate_widths(ROLE, 100)
  end

  def test_passthrough_role_has_no_candidates
    assert_equal [], ImageGen.candidate_widths({ "passthrough" => true }, 500)
  end

  def test_native_only_role_keeps_native_width
    assert_equal [1280], ImageGen.candidate_widths({ "native_only" => true }, 1280)
  end

  def test_multi_role_union_of_widths
    registry = {
      "roles" => { "a" => { "ladder" => [160, 320, 640] }, "b" => { "ladder" => [320, 640, 1280] } },
      "sources" => { "/img/x.png" => { "roles" => %w[a b] } }
    }
    assert_equal [160, 320, 640, 1280], ImageGen.widths_for_source(registry, "/img/x.png", 2000)
    assert_equal [160, 320, 640, 804], ImageGen.widths_for_source(registry, "/img/x.png", 804)
  end

  def test_fingerprint_changes_with_source_and_recipe
    a = ImageGen.fingerprint("/img/x.png", "sha-a", 1, 82)
    refute_equal a, ImageGen.fingerprint("/img/x.png", "sha-b", 1, 82)
    refute_equal a, ImageGen.fingerprint("/img/x.png", "sha-a", 2, 82)
    assert_equal 16, a.length
  end

  def test_aspect_ratio
    assert_equal "1:2", ImageGen.aspect_ratio(400, 800)
    assert_equal "1:1", ImageGen.aspect_ratio(1200, 1200)
  end
end

class GenerateCheckTest < Minitest::Test
  include TestHelpers

  def test_generate_and_check_roundtrip
    with_tmp_root do |root|
      setup_tmp_images(root, SOURCES)
      ImageGen.generate(root)
      assert_empty ImageGen.check(root)
      manifest = ImageGen.load_manifest(root)
      portrait = manifest["images"]["/img/portrait.png"]
      assert_equal 400, portrait["source"]["width"]
      assert_equal 800, portrait["source"]["height"]
      assert_equal "1:2", portrait["source"]["aspect_ratio"]
      assert_equal [320, 400], portrait["variants"].map { |v| v["width"] }
      portrait["variants"].each do |v|
        path = File.join(root, v["url"].sub(%r{\A/}, ""))
        assert File.file?(path), "missing #{v['url']}"
        assert_equal [v["width"], v["height"]], ImageGen.identify(path)
      end
      shared = manifest["images"]["/img/shared.png"]
      assert_equal [160, 320, 480, 640, 960, 1280], shared["variants"].map { |v| v["width"] }
      assert_empty manifest["images"]["/img/banner.png"]["variants"]
      bg = manifest["images"]["/img/bg.png"]
      assert_equal 1, bg["variants"].size
      assert_equal 64, bg["variants"].first["width"]
      assert_equal 64, bg["variants"].first["height"]
    end
  end

  def test_transparent_source_keeps_alpha
    with_tmp_root do |root|
      write_registry(root, { "/img/alpha.png" => { "roles" => ["gig-flyer"] } })
      make_png(File.join(root, "img/alpha.png"), "300x200", transparent: true)
      ImageGen.generate(root)
      v = ImageGen.load_manifest(root)["images"]["/img/alpha.png"]["variants"].first
      out = File.join(root, v["url"].sub(%r{\A/}, ""))
      assert_match(/\Asrgba/, channels_of(out))
      assert_empty ImageGen.check(root)
    end
  end

  def test_orientation_metadata_normalized_before_sizing
    with_tmp_root do |root|
      write_registry(root, { "/img/orient.jpg" => { "roles" => ["gig-flyer"] } })
      make_oriented_jpg(File.join(root, "img/orient.jpg"), "200x100", 6)
      assert_equal [100, 200], ImageGen.identify(File.join(root, "img/orient.jpg"), oriented: true)
      ImageGen.generate(root)
      assert_empty ImageGen.check(root)
      variants = ImageGen.load_manifest(root)["images"]["/img/orient.jpg"]["variants"]
      assert_equal [100], variants.map { |v| v["width"] }
      assert_equal [200], variants.map { |v| v["height"] }
      out = File.join(root, variants.first["url"].sub(%r{\A/}, ""))
      assert_equal [100, 200], ImageGen.identify(out)
    end
  end

  def test_portrait_and_landscape_preserve_aspect
    with_tmp_root do |root|
      write_registry(root, { "/img/p.png" => { "roles" => ["photo"] }, "/img/l.jpg" => { "roles" => ["gig-flyer"] } })
      make_png(File.join(root, "img/p.png"), "400x800")
      make_jpg(File.join(root, "img/l.jpg"), "900x300")
      ImageGen.generate(root)
      manifest = ImageGen.load_manifest(root)
      pw = manifest["images"]["/img/p.png"]["variants"].map { |v| [v["width"], v["height"]] }
      assert_equal [[320, 640], [400, 800]], pw
      lw = manifest["images"]["/img/l.jpg"]["variants"].map { |v| [v["width"], v["height"]] }
      assert_equal [[160, 53], [320, 107], [480, 160], [640, 213]], lw
    end
  end

  def test_missing_output_detected
    with_tmp_root do |root|
      setup_tmp_images(root, SOURCES)
      ImageGen.generate(root)
      v = ImageGen.load_manifest(root)["images"]["/img/flyer.jpg"]["variants"].first
      FileUtils.rm_f(File.join(root, v["url"].sub(%r{\A/}, "")))
      problems = ImageGen.check(root)
      assert problems.any? { |p| p.include?("missing generated output") && p.include?(v["url"]) }
    end
  end

  def test_corrupt_output_detected
    with_tmp_root do |root|
      setup_tmp_images(root, SOURCES)
      ImageGen.generate(root)
      v = ImageGen.load_manifest(root)["images"]["/img/flyer.jpg"]["variants"].first
      File.binwrite(File.join(root, v["url"].sub(%r{\A/}, "")), "corrupted")
      problems = ImageGen.check(root)
      assert problems.any? { |p| p.include?("checksum mismatch") }
    end
  end

  def test_stale_source_detected
    with_tmp_root do |root|
      setup_tmp_images(root, SOURCES)
      ImageGen.generate(root)
      make_png(File.join(root, "img/portrait.png"), "500x900")
      problems = ImageGen.check(root)
      assert problems.any? { |p| p.include?("stale source hash") && p.include?("/img/portrait.png") }
    end
  end

  def test_missing_source_fails_generation_and_check
    with_tmp_root do |root|
      write_registry(root, { "/img/nope.png" => { "roles" => ["gig-flyer"] } })
      assert_raises(RuntimeError) { ImageGen.generate(root) }
      problems = ImageGen.check(root)
      assert problems.any? { |p| p.include?("missing or unreadable source") }
    end
  end

  def test_unregistered_reference_detected
    with_tmp_root do |root|
      setup_tmp_images(root, SOURCES)
      ImageGen.generate(root)
      File.write(File.join(root, "page.html"), "---\n---\n<img src=\"/img/stranger.png\"/>\n")
      problems = ImageGen.check(root)
      assert problems.any? { |p| p.include?("not registered") && p.include?("/img/stranger.png") }
    end
  end

  def test_site_url_placeholder_reference_normalized
    with_tmp_root do |root|
      setup_tmp_images(root, SOURCES)
      ImageGen.generate(root)
      FileUtils.mkdir_p(File.join(root, "_gigs"))
      File.write(File.join(root, "_gigs/2020-01-01-test.md"), "---\nimage: :SITE_URL:/img/flyer.jpg\n---\nbody\n")
      refs = ImageGen.referenced_local_images(root)
      assert_includes refs, "/img/flyer.jpg"
    end
  end

  def test_cleanup_removes_only_owned_obsolete_files
    with_tmp_root do |root|
      gen = File.join(root, ImageGen::GEN_DIR_REL)
      FileUtils.mkdir_p(gen)
      owned = File.join(gen, "x-0123456789abcdef-320w.webp")
      foreign = File.join(gen, "notes.txt")
      FileUtils.touch(owned)
      FileUtils.touch(foreign)
      ImageGen.cleanup_obsolete(gen, {})
      refute File.exist?(owned)
      assert File.exist?(foreign)
    end
  end

  def test_recipe_change_invalidates_check
    with_tmp_root do |root|
      setup_tmp_images(root, SOURCES)
      ImageGen.generate(root)
      write_registry(root, SOURCES, recipe_version: 2)
      problems = ImageGen.check(root)
      assert problems.any? { |p| p.include?("recipe_version") }
    end
  end

  def test_background_keeps_original_when_lossless_webp_not_smaller
    with_tmp_root do |root|
      write_registry(root, { "/img/bg.png" => { "roles" => ["background"] } })
      make_png(File.join(root, "img/bg.png"), "64x64", transparent: true)
      ImageGen.generate(root)
      entry = ImageGen.load_manifest(root)["images"]["/img/bg.png"]
      assert_equal 1, entry["variants"].size
      assert_empty ImageGen.check(root)
    end
  end
end

class RenderingTest < Minitest::Test
  include TestHelpers

  def build_site(root)
    require "jekyll"
    dest = File.join(root, "_site")
    config = Jekyll.configuration({ "source" => root, "destination" => dest, "quiet" => true, "safe" => true })
    Jekyll::Site.new(config).process
    dest
  end

  def prepare_site(root)
    write_registry(root, {
      "/img/poster.png" => { "roles" => %w[gig-flyer photo] },
      "/img/flyer.jpg" => { "roles" => ["gig-flyer"] }
    })
    make_png(File.join(root, "img/poster.png"), "2000x2842")
    make_jpg(File.join(root, "img/flyer.jpg"), "900x1200")
    ImageGen.generate(root)
    FileUtils.mkdir_p(File.join(root, "_includes"))
    FileUtils.mkdir_p(File.join(root, "_layouts"))
    FileUtils.cp(File.join(ImageGen::ROOT, "_includes", "responsive_image.html"), File.join(root, "_includes"))
    File.write(File.join(root, "_config.yml"), "url: https://example.test\ncollections:\n  gigs:\n    output: false\n    future: true\n")
    File.write(File.join(root, "_layouts/default.html"), "{{ content }}")
  end

  def test_include_output_and_absent_gig_image
    with_tmp_root do |root|
      prepare_site(root)
      File.write(File.join(root, "index.html"), "---\nlayout: default\n---\n{% include responsive_image.html src=\"/img/poster.png\" role=\"photo\" alt=\"Poster\" loading=\"eager\" %}\n")
      File.write(File.join(root, "live_all.html"), <<~HTML)
        ---
        layout: default
        ---
        {% for gig in site.gigs %}
        {% if gig.image %}
        {% include responsive_image.html src=gig.image role="gig-flyer" alt=gig.title loading="lazy" %}
        {% endif %}
        {% endfor %}
      HTML
      FileUtils.mkdir_p(File.join(root, "_gigs"))
      File.write(File.join(root, "_gigs/2020-01-01-with-image.md"), "---\ntitle: With image\ngig_date: 2020-01-01\nimage: :SITE_URL:/img/flyer.jpg\n---\nbody\n")
      File.write(File.join(root, "_gigs/2021-01-01-no-image.md"), "---\ntitle: No image\ngig_date: 2021-01-01\n---\nbody\n")
      dest = build_site(root)
      index = File.read(File.join(dest, "index.html"))
      img = index[/<img\b[^>]*>/]
      refute_nil img
      assert_match %r{src="/img/generated/[^"]+"}, img
      assert_match %r{srcset="/img/generated/[^"]+ 320w, /img/generated/[^"]+ 480w}, img
      assert_includes img, 'sizes="(min-width: 64.0625em)'
      assert_includes img, 'width="2000"'
      assert_includes img, 'height="2842"'
      assert_includes img, 'loading="eager"'
      assert_includes img, 'alt="Poster"'
      refute_includes img, "/img/poster.png"
      live = File.read(File.join(dest, "live_all.html"))
      imgs = live.scan(/<img\b[^>]*>/)
      assert_equal 1, imgs.size
      assert_match %r{srcset="/img/generated/[^"]+ 160w}, imgs.first
      assert_includes imgs.first, 'loading="lazy"'
      refute_includes imgs.first, "/img/flyer.jpg"
      refute_match(/responsive_image:missing/, index + live)
      assert_empty ImageGen.check_rendered(root, dest)
    end
  end

  def test_missing_manifest_entry_emits_marker_and_fails_check
    with_tmp_root do |root|
      prepare_site(root)
      File.write(File.join(root, "index.html"), "---\nlayout: default\n---\n{% include responsive_image.html src=\"/img/unregistered.png\" role=\"gig-flyer\" alt=\"x\" %}\n")
      dest = build_site(root)
      html = File.read(File.join(dest, "index.html"))
      assert_match(/responsive_image:missing-manifest-entry/, html)
      refute_match(/<img\b/, html)
      problems = ImageGen.check_rendered(root, dest)
      assert problems.any? { |p| p.include?("responsive_image:missing") }
    end
  end

  def test_wrong_role_emits_marker
    with_tmp_root do |root|
      prepare_site(root)
      File.write(File.join(root, "index.html"), "---\nlayout: default\n---\n{% include responsive_image.html src=\"/img/flyer.jpg\" role=\"photo\" alt=\"x\" %}\n")
      dest = build_site(root)
      html = File.read(File.join(dest, "index.html"))
      assert_match(/responsive_image:missing-manifest-entry/, html)
      refute_match(/<img\b/, html)
    end
  end
end
