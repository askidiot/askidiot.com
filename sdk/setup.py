from setuptools import setup, find_packages

setup(
    name="askidiot",
    version="0.1.0",
    description="Python SDK for askidiot.com",
    packages=find_packages(),
    python_requires=">=3.7",
    extras_require={
        "langchain": ["langchain-core>=0.1.0"],
    },
)
