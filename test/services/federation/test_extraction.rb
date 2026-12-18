require_relative 'test_helper'
require 'ontologies_linked_data'
require 'ostruct'
require 'logger'
require 'stringio'

class TestFederationExtraction < FederationUnitTest
  class Probe < LinkedData::Services::SubmissionMetadataExtractor
    attr_reader :extracted
    def initialize(record)
      super(record)
      @extracted = []
    end
    def extract_version; 'File version'; end
    def extract_ontology_iri; 'File URI'; end
    def extract_each_metadata(_uri, attr, _predicate, _logger)
      @extracted << attr
      {}
    end
    def check_value_from_before_latest_submission(*); nil; end
  end

  def setup
    @sync_setting = LinkedData.settings.enable_metadata_sync
    LinkedData.settings.enable_metadata_sync = true
  end

  def teardown
    LinkedData.settings.enable_metadata_sync = @sync_setting
  end

  def with_canonical_attributes(&block)
    settings = {extractedMetadata: true, namespace: :omv, enforce: []}
    LinkedData::Models::OntologySubmission.stub(:attributes, [:description, :version, :pullLocation]) do
      LinkedData::Models::OntologySubmission.stub(:attribute_settings, settings, &block)
    end
  end

  def record
    item = OpenStruct.new(version: 'Canonical version', uri: 'Canonical URI', description: 'Canonical description')
    item.define_singleton_method(:save) { self }
    item.define_singleton_method(:valid?) { true }
    item
  end

  def test_canonical_metadata_is_not_overwritten_by_file_extraction
    item = record
    extractor = Probe.new(item)
    settings = {extractedMetadata: true, namespace: :omv, enforce: []}
    federation = LinkedData::Services::Federation::Context
    federation.stub(:new, OpenStruct.new(managed?: true)) do
      LinkedData::Models::OntologySubmission.stub(:attributes, [:description, :version, :pullLocation]) do
        LinkedData::Models::OntologySubmission.stub(:attribute_settings, settings) do
          extractor.process(Logger.new(StringIO.new), user_params: {}, heavy_extraction: true)
        end
      end
    end
    assert_equal 'Canonical version', item.version
    assert_equal 'Canonical URI', item.uri
    assert_equal 'Canonical description', item.description
    assert_equal [:pullLocation], extractor.extracted
  end

  def test_local_file_extraction_keeps_existing_behavior
    item = record
    LinkedData::Services::Federation::Context.stub(:new, OpenStruct.new(managed?: false)) do
      Probe.new(item).process(Logger.new(StringIO.new), user_params: {}, heavy_extraction: false)
    end
    assert_equal 'File version', item.version
    assert_equal 'File URI', item.uri
  end

  def test_disabled_sync_never_reads_the_status_and_extracts_as_before
    LinkedData.settings.enable_metadata_sync = false
    item = record
    LinkedData::Services::Federation::Context.stub(:new, ->(*) { raise 'status must not be read' }) do
      Probe.new(item).process(Logger.new(StringIO.new), user_params: {}, heavy_extraction: false)
    end
    assert_equal 'File version', item.version
    assert_equal 'File URI', item.uri
  end

  def test_unreadable_status_keeps_synced_fields_and_processing_continues
    item = record
    extractor = Probe.new(item)
    log = StringIO.new
    LinkedData::Services::Federation::Context.stub(:new, ->(*) { raise IOError, 'https://source.example.org/?apikey=secret' }) do
      with_canonical_attributes { extractor.process(Logger.new(log), user_params: {}, heavy_extraction: true) }
    end
    assert_equal 'Canonical version', item.version
    assert_equal 'Canonical URI', item.uri
    assert_equal 'Canonical description', item.description
    assert_equal [:pullLocation], extractor.extracted
    assert_match(/Metadata sync status unavailable \(IOError\); synced fields kept/, log.string)
    refute_match(/apikey|secret/, log.string)
  end
end
