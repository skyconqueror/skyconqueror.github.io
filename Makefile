install:
	rbenv install 3.1.2 && rbenv local 3.1.2 && bundle install
serve:
	bundle exec jekyll serve
linkcheck:
	linkcheck :4000
print-dead-images:
	./hack/print-dead-images.sh
images:
	ruby hack/generate_images.rb
check-images:
	ruby hack/generate_images.rb --check
test-images:
	ruby hack/test_generate_images.rb