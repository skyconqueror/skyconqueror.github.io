#!/usr/bin/env ruby

require "yaml"
require "json"
require "digest"
require "fileutils"
require "open3"
require "time"

module ImageGen
  ROOT = File.expand_path("..", __dir__)
  REGISTRY_REL = "_data/image_sources.yml"
  MANIFEST_REL = "_data/generated_images.json"
  GEN_DIR_REL = "img/generated"
  GEN_NAME_RE = /\A.+-[0-9a-f]{16}-\d+w\.webp\z/
  REF_RE = /(?::SITE_URL:)?\/?(img\/[A-Za-z0-9_.\-\/]+\.(?:png|jpe?g|webp|gif))/i
  SCAN_GLOBS = [
    "*.html", "*.md",
    "_includes/*.html", "_layouts/*.html", "_gigs/*.md",
    "css/*.css", "press/*.md", "press/*.html", "legal/*.html", "legal/*.md"
  ].freeze

  module_function

  def magick
    @magick ||= begin
      bin = ENV["MAGICK_BIN"]
      if bin.nil? || bin.empty?
        begin
          _out, _err, st = Open3.capture3("magick", "-version")
          bin = "magick" if st.success?
        rescue Errno::ENOENT
        end
        if bin.nil? || bin.empty?
          begin
            _out, _err, st = Open3.capture3("convert", "-version")
            raise "ImageMagick (magick or convert) not found in PATH" unless st.success?
            bin = "convert"
          rescue Errno::ENOENT
            raise "ImageMagick (magick or convert) not found in PATH"
          end
        end
      end
      bin
    end
  end

  def encoder_info
    out, _err, st = Open3.capture3(magick, "-version")
    raise "cannot run #{magick} -version" unless st.success?
    out.lines.first.to_s.strip
  end

  def assert_webp_support!
    out, _err, st = Open3.capture3(magick, "-list", "format")
    raise "cannot list ImageMagick formats" unless st.success?
    raise "ImageMagick WebP delegate missing (no WEBP in `#{magick} -list format`)" unless out =~ /^\s*\*?\s*WEBP/i
  end

  def sha256_file(path)
    Digest::SHA256.file(path).hexdigest
  end

  def identify(path, oriented: false)
    args = [magick, path]
    args += ["-auto-orient"] if oriented
    args += ["-format", "%w %h", "info:"]
    out, err, st = Open3.capture3(*args)
    raise "unreadable image #{path}: #{err.strip}" unless st.success?
    w, h = out.strip.split(/\s+/)
    [w.to_i, h.to_i]
  end

  def load_registry(root = ROOT)
    path = File.join(root, REGISTRY_REL)
    raise "missing registry #{path}" unless File.file?(path)
    data = YAML.safe_load(File.read(path), permitted_classes: [Symbol], aliases: true)
    raise "registry must define recipe_version, quality, roles, sources" unless data.is_a?(Hash) && data["roles"].is_a?(Hash) && data["sources"].is_a?(Hash)
    data["sources"].each do |key, src|
      raise "invalid registry key #{key}" unless key.is_a?(String) && key.start_with?("/img/")
      roles = src["roles"]
      raise "invalid roles for #{key}" unless roles.is_a?(Array) && roles.all? { |r| data["roles"].key?(r) }
    end
    data
  end

  def load_manifest(root = ROOT)
    path = File.join(root, MANIFEST_REL)
    raise "missing manifest #{path} (run: ruby hack/generate_images.rb)" unless File.file?(path)
    JSON.parse(File.read(path))
  end

  def candidate_widths(role_def, source_width)
    return [] if role_def["passthrough"]
    return [source_width] if role_def["native_only"]
    ladder = role_def["ladder"] || []
    widths = ladder.select { |w| w <= source_width }
    if source_width < ladder.max && !widths.include?(source_width)
      widths << source_width
    end
    widths.sort.uniq
  end

  def widths_for_source(registry, key, source_width)
    registry["sources"][key]["roles"]
      .flat_map { |r| candidate_widths(registry["roles"][r], source_width) }
      .uniq.sort
  end

  def fingerprint(key, source_sha, recipe_version, quality)
    Digest::SHA256.hexdigest([key, source_sha, "recipe=#{recipe_version}", "quality=#{quality}", "format=webp"].join("|"))[0, 16]
  end

  def variant_relpath(key, fp, width)
    base = File.basename(key, File.extname(key))
    "#{GEN_DIR_REL}/#{base}-#{fp}-#{width}w.webp"
  end

  def aspect_ratio(w, h)
    g = w.gcd(h)
    "#{w / g}:#{h / g}"
  end

  def encode_variant(src_path, width, out_path, profile, quality)
    args = [magick, src_path, "-auto-orient", "-colorspace", "sRGB", "-strip"]
    if profile == :lossless
      args += ["-define", "webp:lossless=true"]
    else
      args += ["-resize", "#{width}x>", "-quality", quality.to_s, "-sampling-factor", "4:4:4"]
    end
    args << out_path
    _out, err, st = Open3.capture3(*args)
    raise "encode failed #{src_path} -> #{out_path}: #{err.strip}" unless st.success?
  end

  def profile_for(registry, key)
    registry["sources"][key]["roles"].any? { |r| registry["roles"][r]["native_only"] } ? :lossless : :lossy
  end

  def cleanup_obsolete(gen_dir, expected)
    return unless Dir.exist?(gen_dir)
    Dir.children(gen_dir).sort.each do |name|
      next unless name =~ GEN_NAME_RE
      rel = "#{GEN_DIR_REL}/#{name}"
      FileUtils.rm_f(File.join(gen_dir, name)) unless expected[rel]
    end
  end

  def build_entry(root, registry, key)
    path = File.join(root, key.sub(%r{\A/}, ""))
    raise "missing source file: #{key}" unless File.file?(path)
    raise "unreadable source file: #{key}" unless File.readable?(path)
    sha = sha256_file(path)
    w, h = identify(path, oriented: true)
    raise "zero-size source: #{key}" if w <= 0 || h <= 0
    fp = fingerprint(key, sha, registry["recipe_version"], registry["quality"])
    profile = profile_for(registry, key)
    widths = widths_for_source(registry, key, w)
    variants = []
    widths.each do |vw|
      rel = variant_relpath(key, fp, vw)
      out = File.join(root, rel)
      FileUtils.mkdir_p(File.dirname(out))
      encode_variant(path, vw, out, profile, registry["quality"])
      ow, oh = identify(out)
      vh = (h * vw.to_f / w).round
      raise "dimension mismatch for #{rel}: got #{ow}x#{oh}, expected #{vw}x#{vh}" unless ow == vw && oh == vh
      raise "upscale detected for #{rel}" if vw > w
      variants << { "width" => ow, "height" => oh, "url" => "/#{rel}", "sha256" => sha256_file(out), "bytes" => File.size(out) }
    end
    if profile == :lossless && variants.size == 1
      webp = variants.first
      if webp["bytes"] >= File.size(path)
        FileUtils.rm_f(File.join(root, webp["url"].sub(%r{\A/}, "")))
        variants = [{ "width" => w, "height" => h, "url" => key, "sha256" => sha, "bytes" => File.size(path) }]
      end
    end
    {
      "source" => { "path" => key, "width" => w, "height" => h, "sha256" => sha, "bytes" => File.size(path), "aspect_ratio" => aspect_ratio(w, h) },
      "roles" => registry["sources"][key]["roles"],
      "recipe_version" => registry["recipe_version"],
      "variants" => variants
    }
  end

  def generate(root = ROOT)
    registry = load_registry(root)
    assert_webp_support!
    gen_dir = File.join(root, GEN_DIR_REL)
    FileUtils.mkdir_p(gen_dir)
    expected = {}
    images = {}
    registry["sources"].keys.sort.each do |key|
      entry = build_entry(root, registry, key)
      entry["variants"].each { |v| expected[v["url"].sub(%r{\A/}, "")] = true }
      images[key] = entry
    end
    cleanup_obsolete(gen_dir, expected)
    manifest = {
      "meta" => {
        "generator" => "hack/generate_images.rb",
        "recipe_version" => registry["recipe_version"],
        "quality" => registry["quality"],
        "encoder" => encoder_info,
        "generated_at" => Time.now.utc.iso8601
      },
      "images" => images
    }
    File.write(File.join(root, MANIFEST_REL), JSON.pretty_generate(manifest) + "\n")
    total = images.values.sum { |e| e["variants"].sum { |v| v["bytes"] } }
    puts "generated #{images.values.sum { |e| e["variants"].size }} variants for #{images.size} sources (#{total} bytes)"
    manifest
  end

  def referenced_local_images(root = ROOT)
    refs = {}
    SCAN_GLOBS.each do |glob|
      Dir.glob(File.join(root, glob)).sort.each do |file|
        next unless File.file?(file)
        File.read(file, mode: "rb").scan(REF_RE) do |m|
          path = m[0]
          next if path.start_with?("img/generated/")
          refs["/#{path}"] = true
        end
      end
    end
    refs.keys.sort
  end

  def check(root = ROOT)
    problems = []
    begin
      registry = load_registry(root)
    rescue StandardError => e
      return ["registry error: #{e.message}"]
    end
    referenced_local_images(root).each do |key|
      problems << "referenced image is not registered in #{REGISTRY_REL}: #{key}" unless registry["sources"].key?(key)
    end
    begin
      manifest = load_manifest(root)
    rescue StandardError => e
      problems << "manifest error: #{e.message}"
      manifest = { "meta" => {}, "images" => {} }
    end
    problems << "manifest recipe_version #{manifest.dig('meta', 'recipe_version').inspect} != registry #{registry['recipe_version'].inspect}" if manifest.dig("meta", "recipe_version") != registry["recipe_version"]
    missing_keys = registry["sources"].keys - manifest.fetch("images", {}).keys
    extra_keys = manifest.fetch("images", {}).keys - registry["sources"].keys
    missing_keys.each { |k| problems << "manifest missing entry for registered source #{k}" }
    extra_keys.each { |k| problems << "manifest entry for unregistered source #{k}" }
    registry["sources"].keys.sort.each do |key|
      path = File.join(root, key.sub(%r{\A/}, ""))
      unless File.file?(path) && File.readable?(path)
        problems << "missing or unreadable source file: #{key}"
        next
      end
      entry = manifest.fetch("images", {})[key]
      next if entry.nil?
      sha = sha256_file(path)
      problems << "stale source hash for #{key} (source changed; rerun generator)" if entry.dig("source", "sha256") != sha
      begin
        w, h = identify(path, oriented: true)
      rescue StandardError => e
        problems << "unreadable source image #{key}: #{e.message}"
        next
      end
      if entry.dig("source", "width") != w || entry.dig("source", "height") != h
        problems << "source dimensions changed for #{key}: manifest #{entry.dig('source', 'width')}x#{entry.dig('source', 'height')}, actual #{w}x#{h}"
      end
      expected_widths = widths_for_source(registry, key, w)
      actual_widths = entry.fetch("variants", []).map { |v| v["width"] }.sort
      if expected_widths != actual_widths
        problems << "variant width set mismatch for #{key}: expected #{expected_widths.inspect}, manifest has #{actual_widths.inspect}"
      end
      entry.fetch("variants", []).each do |v|
        vpath = File.join(root, v["url"].sub(%r{\A/}, ""))
        if !File.file?(vpath)
          problems << "missing generated output for #{key}: #{v['url']}"
          next
        end
        problems << "checksum mismatch (corrupt or stale output) for #{v['url']}" if sha256_file(vpath) != v["sha256"]
        begin
          ow, oh = identify(vpath)
        rescue StandardError => e
          problems << "unreadable generated output #{v['url']}: #{e.message}"
          next
        end
        problems << "dimension mismatch for #{v['url']}: manifest #{v['width']}x#{v['height']}, actual #{ow}x#{oh}" unless ow == v["width"] && oh == v["height"]
        problems << "variant wider than source for #{v['url']} (upscale)" if v["width"] > w
      end
    end
    problems
  end

  def check_rendered(root = ROOT, site_dir = File.join(root, "_site"))
    problems = []
    begin
      registry = load_registry(root)
      manifest = load_manifest(root)
    rescue StandardError => e
      return ["cannot validate rendered site: #{e.message}"]
    end
    passthrough = registry["sources"].select { |_k, s| s["roles"].any? { |r| registry["roles"][r]["passthrough"] } }.keys
    url_to_variant = {}
    manifest.fetch("images", {}).each do |key, entry|
      entry.fetch("variants", []).each { |v| url_to_variant[v["url"]] = [key, v] }
    end
    registry["sources"].keys.sort.each do |key|
      unless File.file?(File.join(site_dir, key.sub(%r{\A/}, "")))
        problems << "original URL not reachable in built site: #{key}"
      end
    end
    html_files = Dir.glob(File.join(site_dir, "**", "*.html")).sort
    problems << "no HTML files found under #{site_dir} (build the site first)" if html_files.empty?
    html_files.each do |file|
      rel = file.sub("#{site_dir}/", "")
      html = File.read(file, mode: "rb")
      html.scan(/<!--\s*responsive_image:missing[^>]*-->/i) do |m|
        problems << "#{rel}: #{m.strip}"
      end
      html.scan(/<img\b[^>]*>/i) do |tag|
        attrs = tag.scan(/([a-zA-Z][a-zA-Z0-9-]*)\s*=\s*"([^"]*)"/).to_h
        src = attrs["src"]
        next if src.nil? || src.empty?
        if src =~ /\Ahttps?:\/\//i
          if src =~ %r{\Ahttps?://[^/]+/img/}i
            problems << "#{rel}: absolute site image URL in <img src>: #{src}"
          end
          next
        end
        next if src.start_with?("data:")
        unless src.start_with?("/")
          problems << "#{rel}: image URL not root-relative: #{src}"
        end
        unless File.file?(File.join(site_dir, src.sub(%r{\A/}, "")))
          problems << "#{rel}: image URL not present in built site: #{src}"
        end
        if src.start_with?("/img/") && !src.start_with?("/#{GEN_DIR_REL}/")
          if passthrough.include?(src)
            problems << "#{rel}: missing alt on passthrough image #{src}" if attrs["alt"].to_s.empty?
          else
            problems << "#{rel}: managed large original used in src: #{src}"
          end
        end
        if src.start_with?("/#{GEN_DIR_REL}/") && !url_to_variant.key?(src)
          problems << "#{rel}: generated URL not in manifest: #{src}"
        end
        next unless url_to_variant.key?(src)
        key, _v = url_to_variant[src]
        entry = manifest["images"][key]
        if attrs["alt"].to_s.empty?
          problems << "#{rel}: missing alt attribute for #{src}"
        end
        if attrs["width"] && attrs["width"].to_i != entry.dig("source", "width")
          problems << "#{rel}: width attr #{attrs['width']} != intrinsic #{entry.dig('source', 'width')} for #{src}"
        end
        if attrs["height"] && attrs["height"].to_i != entry.dig("source", "height")
          problems << "#{rel}: height attr #{attrs['height']} != intrinsic #{entry.dig('source', 'height')} for #{src}"
        end
        if attrs["width"].nil? || attrs["height"].nil?
          problems << "#{rel}: missing width/height attributes for #{src}"
        end
        srcset = attrs["srcset"]
        next if srcset.nil? || srcset.empty?
        widths = []
        srcset.split(",").each do |pair|
          u, d = pair.strip.split(/\s+/, 2)
          unless d =~ /\A\d+w\z/
            problems << "#{rel}: invalid srcset descriptor #{pair.strip.inspect} for #{src}"
            next
          end
          widths << d.to_i
          unless u.start_with?("/#{GEN_DIR_REL}/")
            problems << "#{rel}: non-generated srcset URL #{u}"
            next
          end
          v = url_to_variant[u]
          if v.nil?
            problems << "#{rel}: srcset URL not in manifest: #{u}"
          elsif v[0] != key
            problems << "#{rel}: srcset URL #{u} belongs to different source #{v[0]}"
          end
          unless File.file?(File.join(site_dir, u.sub(%r{\A/}, "")))
            problems << "#{rel}: srcset URL not present in built site: #{u}"
          end
        end
        allowed = entry.fetch("variants", []).map { |v| v["width"] }
        (widths - allowed).each do |w|
          problems << "#{rel}: srcset width #{w}w not a manifest variant of #{key}"
        end
        unless widths.include?(url_to_variant[src][1]["width"])
          problems << "#{rel}: src candidate not present in its own srcset: #{src}"
        end
      end
    end
    Dir.glob(File.join(site_dir, "**", "*.css")).sort.each do |file|
      rel = file.sub("#{site_dir}/", "")
      File.read(file, mode: "rb").scan(/url\(\s*["']?([^"')]+)["']?\s*\)/) do |m|
        u = m[0]
        next unless u.include?("/img/")
        if u =~ /\Ahttps?:\/\//i
          if u =~ %r{\Ahttps?://[^/]+/img/}i
            problems << "#{rel}: absolute site image URL in CSS: #{u}"
          end
          next
        end
        unless u.start_with?("/")
          problems << "#{rel}: image URL not root-relative in CSS: #{u}"
        end
        unless File.file?(File.join(site_dir, u.sub(%r{\A/}, "")))
          problems << "#{rel}: CSS image URL not present in built site: #{u}"
        end
        if u.start_with?("/img/") && !u.start_with?("/#{GEN_DIR_REL}/") && !passthrough.include?(u)
          problems << "#{rel}: managed large original used as CSS background: #{u}"
        end
      end
    end
    problems
  end

  def list_managed(root = ROOT)
    load_registry(root)["sources"].keys.sort.map { |k| k.sub(%r{\A/}, "") }
  end
end

if __FILE__ == $PROGRAM_NAME
  root = ImageGen::ROOT
  cmd = ARGV[0] || "generate"
  case cmd
  when "generate"
    ImageGen.generate(root)
  when "--check"
    problems = ImageGen.check(root)
    if problems.empty?
      puts "images OK: registry coverage, source hashes, manifest, outputs, checksums, dimensions"
    else
      problems.each { |p| warn "FAIL: #{p}" }
      exit 1
    end
  when "--check-rendered"
    site_dir = ARGV[1] || File.join(root, "_site")
    problems = ImageGen.check_rendered(root, site_dir)
    if problems.empty?
      puts "rendered OK: #{site_dir} uses only generated variants, valid descriptors, root-relative URLs"
    else
      problems.each { |p| warn "FAIL: #{p}" }
      exit 1
    end
  when "--list-managed"
    puts ImageGen.list_managed(root)
  else
    warn "usage: ruby hack/generate_images.rb [generate|--check|--check-rendered [_site]|--list-managed]"
    exit 2
  end
end
