"""runtime-values.py: Druid's common runtime string, the catalog's with kx's lines after it.

helm replaces a string value rather than merging it, so a runtime string kx
sets whole would restate the catalog's and drift from it. These tests hold the
helper to composing the two in that order, to leaving the service strings that
replace the catalog's on purpose alone, and to refusing a catalog that no longer
sets the string rather than deploying kx's lines alone.
"""

import json

import pytest
import yaml

HELPER = "stack/data/druid/runtime-values.py"

CATALOG = {
    "hostedId": "prod",
    "runtime": "druid.startup.logging.logProperties=true\ndruid.storage.type=s3\n",
    "router": {"replicas": 2, "runtime": "druid.router.http.numMaxThreads=32"},
}

LOCAL = {
    "hostedId": "kx",
    "runtime": "\ndruid.s3.endpoint.url=http://minio.minio.svc.cluster.local:9000\n",
    "router": {"runtime": "druid.global.http.numMaxThreads=10"},
}


@pytest.fixture
def helper(load_script):
    return load_script(HELPER)


def properties(text: str) -> dict:
    """A properties string as Druid's loader reads it: the last value for a key wins."""
    read = {}
    for line in text.splitlines():
        if line and not line.startswith("#"):
            key, _, value = line.partition("=")
            read[key] = value
    return read


class TestCompose:
    def test_the_catalogs_lines_then_kxs(self, helper):
        assert helper.compose(CATALOG, LOCAL) == {
            "runtime": "druid.startup.logging.logProperties=true\ndruid.storage.type=s3\n\n"
                       f"{helper.MARKER}\n"
                       "druid.s3.endpoint.url=http://minio.minio.svc.cluster.local:9000",
        }

    def test_a_service_string_is_left_to_replace_the_catalogs(self, helper):
        # values-local.yaml's router string reaches helm unchanged and replaces the
        # catalog's, which is what its laptop sizing is for.
        assert "router" not in helper.compose(CATALOG, LOCAL)

    def test_a_property_kx_sets_again_wins(self, helper):
        composed = helper.compose(CATALOG, {"runtime": "druid.storage.type=local"})["runtime"]
        assert properties(composed)["druid.storage.type"] == "local"
        assert properties(composed)["druid.startup.logging.logProperties"] == "true"

    @pytest.mark.parametrize("local", [{"hostedId": "kx"}, {"runtime": None}],
                             ids=["no-runtime", "a-null"])
    def test_nothing_to_compose(self, helper, local):
        assert helper.compose(CATALOG, local) == {}

    @pytest.mark.parametrize("catalog", [{}, {"runtime": ["a list"]}],
                             ids=["no-runtime", "not-a-string"])
    def test_a_catalog_that_does_not_set_the_string_is_refused(self, helper, catalog):
        with pytest.raises(SystemExit) as e:
            helper.compose(catalog, LOCAL)
        assert "adds lines to runtime, which the catalog's values do not set" in str(e.value.code)


class TestLoad:
    def test_a_mapping(self, helper, tmp_path):
        path = tmp_path / "values.yaml"
        path.write_text("runtime: |-\n  a=1\n")
        assert helper.load(str(path)) == {"runtime": "a=1"}

    def test_a_file_that_is_not_there(self, helper, tmp_path):
        with pytest.raises(SystemExit) as e:
            helper.load(str(tmp_path / "absent.yaml"))
        assert "cannot read" in str(e.value.code) and "No such file" in str(e.value.code)

    def test_a_file_that_does_not_parse(self, helper, tmp_path):
        path = tmp_path / "values.yaml"
        path.write_text("runtime: [unclosed\n")
        with pytest.raises(SystemExit) as e:
            helper.load(str(path))
        assert "does not parse as YAML" in str(e.value.code)

    @pytest.mark.parametrize("text", ["", "- a list\n", "a scalar\n"],
                             ids=["empty", "a-list", "a-scalar"])
    def test_a_file_that_is_not_a_mapping(self, helper, tmp_path, text):
        path = tmp_path / "values.yaml"
        path.write_text(text)
        with pytest.raises(SystemExit) as e:
            helper.load(str(path))
        assert "is not a mapping of values" in str(e.value.code)


class TestCommandLine:
    @pytest.fixture
    def files(self, tmp_path):
        catalog, local = tmp_path / "catalog.yaml", tmp_path / "values-local.yaml"
        catalog.write_text(yaml.safe_dump(CATALOG))
        local.write_text(yaml.safe_dump(LOCAL))
        return str(catalog), str(local)

    def test_prints_values_helm_reads_back_as_the_composed_string(self, helper, run_script,
                                                                   files):
        run = run_script(HELPER, *files)
        assert (run.status, run.err) == (0, "")
        assert json.loads(run.out) == yaml.safe_load(run.out) == helper.compose(CATALOG, LOCAL)

    def test_refuses_a_catalog_that_dropped_the_string(self, run_script, tmp_path, files):
        catalog = tmp_path / "old-catalog.yaml"
        catalog.write_text(yaml.safe_dump({"hostedId": "prod"}))
        run = run_script(HELPER, str(catalog), files[1])
        assert (run.status, run.out) == (1, "")
        assert "adds lines to runtime" in run.err

    @pytest.mark.parametrize("args", [(), ("catalog.yaml",), ("a", "b", "c")],
                             ids=["nothing", "one", "one-too-many"])
    def test_anything_but_two_files_prints_the_usage(self, run_script, args):
        run = run_script(HELPER, *args)
        assert (run.status, run.out) == (2, "")
        assert "usage: " in run.err and "<catalog-values.yaml> <values-local.yaml>" in run.err
