# Context
I am trying to write my Master's thesis and want to work on the part of my contribution/implementation. 
This part focuses on the architecture of the solution, how it has being validated, results, with 
a final section as a summary with future perspectives.

The contribution part mainly focuses on what we added to the existing tool, it should be added as a note 
in the final document to mention that in the introduction of the contribution part.

I will be working on the various parts mentioned above in separate markdown files. The markdown files 
would be then given to an agent to aggregate all the results and generate the latex code, in the 
context of an existing code base for the previous two parts of my thesis (background and state of the 
art).

## Handling References
For any references during the creation of the markdown files they should be added at the end 
of the final generated file. It is the job of the integrator agent to cross reference them to actual 
references given the context it has of the thesis code base, and flag any ones that don't map 
cleanly.

# Target
Now I want to work on the validation section of my thesis, which focuses on my approach for validating 
the work I have done. The code is present in ../../ and the documentation, with the rationale for 
some of the test scenarios along with an overview of the validation framework is in ../ the docs 
folder. The goal of this section is to show my contribution in terms of validation since it is 
something missing at least in the reviewed literature.

# Task
The previous chapter detailing our approach and its architecture is detailed in ./architecture.md.
I want the agent to help me in drafting the markdown file for the validation chapter given the 
context you have. The document includes any visuals required. The visuals should be in an appropriate 
format for the thesis. There are also some tables which I want you have as markdown, and create a 
separate ./tables folder where you put tables code in latex.
Diagrams should be part of the markdown as mermaid diagrams. These are just for documentation. The 
main diagrams should be saved in a ./diagrams folder which would contain python code using graphviz 
or the diagrams library. I would then use the diagrams scripts to generate the diagrams
1. I want you to fill in missing parts indicted with in {ALL CAPS COMMENTS} withing the ../framework.md
document, without changing the core of the current information
2. I want you to tidy up the current framework, generating an ./framework.md document with the full: 
explanation + visuals + tables.

For the framework, if one of the proposed solutions coincides with the ./investigating_approach.md 
by Bellal et al. make sure to reference it, and mention that I got inspired it.

# Resources
You can find my current thesis in ./main.txt

# Diagrams
For the diagrams that are not plots provided by me (meaning that are Mermaid diagram in the markdown) 
The graphviz scripts should have then named appropriate and prefixed by contribution_. For the 
validation chapter if the diagrams refer to experiments then they have to have the name 
contribution_{experiment}.

For the final document you should add a list of the diagram names and add their path as 
./diagrams/{generated name}, along with any plots used or mentioned in the markdown.

The diagram scripts should generate png format

# Notes
For any things in the output markdown that need some looking into or modification, make sure to add them 
into a notes section. For example if a result is absurdly wrong add it there and say that 
it needs fixing later on.

